//
//  CompoundFile.swift
//
//
//  Created by Hugh Bellamy on 06/10/2020.
//

import DataStream
import Foundation

/// A compound file ([MS-CFB]), also known as a structured storage or OLE2 file: the container used by
/// .msg, .doc, .xls, .ppt, .msi, Thumbs.db and many other formats.
///
/// Opening a file does only the work needed to read it safely: it checks the header and finds the sectors
/// that hold the FAT, Mini FAT, directory and mini stream. Nothing is copied: the FAT and directory entries
/// are read straight from the file's bytes when needed. A `CompoundFile` never changes after it is opened,
/// so it and its storages and streams can be used from several threads at once.
///
/// Opening is lenient about defects in the header and the structures that describe the file, and records
/// each one in `warnings`. Reading a stream is strict: if its sector chain is broken, the read throws rather than
/// return wrong data. `validate()` checks everything else, for tools that need to know exactly what is wrong.
public final class CompoundFile: CustomStringConvertible {
    /// The bytes of the compound file.
    public let fileData: Data

    /// [MS-CFB] 2.2 Compound File Header.
    public let header: CompoundFileHeader

    /// The size of a sector in bytes: 512 in a version 3 file, 4096 in a version 4 file. The header
    /// occupies the first sector's worth of bytes.
    public let sectorSize: Int

    /// The size of a mini sector in bytes (always 64).
    public let miniSectorSize: Int

    /// The major version used to read the file: 3 or 4. This is `header.majorVersion` unless that is
    /// damaged, in which case it is worked out from the sector shift.
    public let majorVersion: UInt16

    /// Streams smaller than this many bytes are in the mini stream: always 4096, whatever the header says.
    public let miniStreamCutoffSize: UInt32

    /// The number of sectors after the header that are at least partly in the file. If the file ends part
    /// way through its last sector, the missing bytes read as zeroes.
    public let sectorCount: Int

    /// The DIFAT sectors, in chain order, as far as they were needed and could be followed.
    public let difatSectorLocations: [UInt32]

    /// The FAT's sectors, in order, as listed by the header's DIFAT array and then the DIFAT sectors: only
    /// as many as are needed to cover every sector in the file. Entries that are not sectors in the file are
    /// kept as they are; the FAT entries they would hold read as FREESECT.
    public let fatSectorLocations: [UInt32]

    /// The directory's sectors, in chain order.
    public let directorySectorLocations: [UInt32]

    /// The sectors that hold the mini stream (the root entry's chain), in order.
    public let miniStreamSectorLocations: [UInt32]

    /// The Mini FAT's sectors, in chain order: only as many as are needed to cover the mini stream.
    public let miniFATSectorLocations: [UInt32]

    /// Defects in the file's structure that were found and worked around while opening it. Empty for a
    /// valid file. See `validate()` for a full check.
    public let warnings: [CompoundFileWarning]

    /// The number of directory entries in the directory sectors, including unallocated ones.
    public let directoryEntryCount: Int

    /// The number of mini sectors that the mini stream's sectors can hold.
    public let miniSectorCapacity: Int

    /// Each storage's children, worked out the first time they are needed.
    private let childIndexLock = NSLock()
    private var childIDs = [UInt32: [UInt32]]()
    /// Each storage's children by name, worked out the first time they are needed.
    private var childrenByName = [UInt32: [String: UInt32]]()
    /// Each storage's children by uppercased name, worked out the first time a name isn't found exactly.
    private var uppercasedChildIndexes = [UInt32: [String: UInt32]]()

    /// Opens a compound file held in memory.
    public init(data: Data) throws {
        self.fileData = data
        guard data.count >= 512 else {
            throw CompoundFileError.fileTooSmall(size: data.count)
        }

        var headerStream = DataStream(data)
        let header = try CompoundFileHeader(dataStream: &headerStream)
        self.header = header

        // Fields that [MS-CFB] fixes for each version can be worked out when they are damaged. Only an
        // unknown version with an unknown sector shift is beyond repair.
        var warnings = [CompoundFileWarning]()
        let majorVersion: UInt16
        switch (header.majorVersion, header.sectorShift) {
        case (3, _), (4, _):
            majorVersion = header.majorVersion
        case (_, 9), (_, 12):
            majorVersion = header.sectorShift == 9 ? 3 : 4
            warnings.append(.invalidHeaderField(field: "major version", value: UInt32(header.majorVersion), assumed: UInt32(majorVersion)))
        default:
            throw CompoundFileError.invalidVersion(version: header.majorVersion)
        }
        self.majorVersion = majorVersion
        let sectorShift: UInt16 = majorVersion == 3 ? 9 : 12
        if header.sectorShift != sectorShift {
            warnings.append(.invalidHeaderField(field: "sector shift", value: UInt32(header.sectorShift), assumed: UInt32(sectorShift)))
        }
        if header.miniSectorShift != 6 {
            warnings.append(.invalidHeaderField(field: "mini sector shift", value: UInt32(header.miniSectorShift), assumed: 6))
        }
        if header.miniStreamCutoffSize != 4096 {
            warnings.append(.invalidHeaderField(field: "mini stream cutoff size", value: header.miniStreamCutoffSize, assumed: 4096))
        }
        self.miniStreamCutoffSize = 4096

        let sectorSize = 1 << Int(sectorShift)
        self.sectorSize = sectorSize
        self.miniSectorSize = 64
        let sectorCount = min(data.count > sectorSize ? (data.count - 1) / sectorSize : 0,
                              Int(exactly: UInt64(CompoundFileSector.MAXREGSECT) + 1) ?? Int.max)
        self.sectorCount = sectorCount
        let entriesPerSector = sectorSize / 4
        var fatLocations = [UInt32]()
        var difatLocations = [UInt32]()
        var directorySectors = [UInt32]()
        var miniStreamSectors = [UInt32]()
        var miniFATSectors = [UInt32]()
        var miniSectorCapacity = 0

        try data.withUnsafeBytes { bytes in
            let file = FileBytes(bytes: bytes, sectorSize: sectorSize, sectorCount: sectorCount, majorVersion: majorVersion)

            // FAT sector locations: enough to describe every sector in the file. The first 109 are in the
            // header; the rest are in the DIFAT sector chain.
            let neededFATSectors = (sectorCount + entriesPerSector - 1) / entriesPerSector
            fatLocations = Array(header.DIFAT.prefix(neededFATSectors))
            if fatLocations.count < neededFATSectors {
                let neededDIFATSectors = (neededFATSectors - fatLocations.count + entriesPerSector - 2) / (entriesPerSector - 1)
                difatLocations = CompoundFile.followStructureChain(
                    start: header.firstDIFATSectorLocation, chain: .difat, sectorCount: sectorCount,
                    stopAfter: neededDIFATSectors, warnings: &warnings,
                    next: { file.uint32(at: file.sectorOffset($0) + sectorSize - 4) })
                fatLocations.reserveCapacity(neededFATSectors)
                for sector in difatLocations {
                    let base = file.sectorOffset(sector)
                    for i in 0..<(entriesPerSector - 1) where fatLocations.count < neededFATSectors {
                        fatLocations.append(file.uint32(at: base + i * 4))
                    }
                }
            }
            for (index, location) in fatLocations.enumerated() where !file.isSector(location) {
                if index < header.numberOfFATSectors || location != CompoundFileSector.FREESECT {
                    warnings.append(.fatSectorMissing(index: index, location: location))
                }
            }
            for index in fatLocations.count..<max(fatLocations.count, min(neededFATSectors, clampedInt(header.numberOfFATSectors))) {
                warnings.append(.fatSectorMissing(index: index, location: CompoundFileSector.FREESECT))
            }
            let fat = FATView(file: file, locations: fatLocations)

            // Directory.
            directorySectors = CompoundFile.followStructureChain(
                start: header.firstDirectorySectorLocation, chain: .directory, sectorCount: sectorCount,
                warnings: &warnings, next: fat.entry)
            let directory = DirectoryView(file: file, sectors: directorySectors)
            guard directory.count > 0, directory.objectType(0) == CompoundFileObjectType.rootStorageObject.rawValue else {
                throw CompoundFileError.invalidRootEntry
            }

            // Mini stream: the root entry's chain.
            if directory.streamSize(0) > 0 {
                miniStreamSectors = CompoundFile.followStructureChain(
                    start: directory.startSector(0), chain: .miniStream, sectorCount: sectorCount,
                    warnings: &warnings, next: fat.entry)
            }
            miniSectorCapacity = miniStreamSectors.count * (sectorSize / 64)

            // Mini FAT: as many sectors as are needed to describe the mini stream.
            let neededMiniFATSectors = (miniSectorCapacity + entriesPerSector - 1) / entriesPerSector
            if neededMiniFATSectors > 0 {
                miniFATSectors = CompoundFile.followStructureChain(
                    start: header.firstMiniFATSectorLocation, chain: .miniFAT, sectorCount: sectorCount,
                    stopAfter: neededMiniFATSectors, warnings: &warnings, next: fat.entry)
            }
        }

        self.fatSectorLocations = fatLocations
        self.difatSectorLocations = difatLocations
        self.directorySectorLocations = directorySectors
        self.directoryEntryCount = directorySectors.count * (sectorSize / Int(CompoundFileDirectoryEntry.size))
        self.miniStreamSectorLocations = miniStreamSectors
        self.miniFATSectorLocations = miniFATSectors
        self.miniSectorCapacity = miniSectorCapacity
        self.warnings = warnings
    }

    /// Opens the compound file at `url`.
    ///
    /// If `memoryMapped` (the default), the file is memory-mapped where the system considers that safe, so
    /// that only the parts that are read are loaded, which makes opening a large file fast. The file must
    /// then not be changed while it is open: if another process truncates it, reading the missing part
    /// crashes the process. Pass `false` to read the whole file into memory up front instead.
    public convenience init(contentsOf url: URL, memoryMapped: Bool = true) throws {
        try self.init(data: Data(contentsOf: url, options: memoryMapped ? .mappedIfSafe : []))
    }

    /// Opens the compound file that starts at `dataStream`'s current position and runs to its end.
    /// Reads to the end of `dataStream`.
    public convenience init(dataStream: inout DataStream) throws {
        try self.init(data: dataStream.readData(count: dataStream.remainingCount))
    }

    // MARK: - Storages

    /// The root storage: the top of the directory tree.
    public var rootStorage: CompoundFileStorage {
        return CompoundFileStorage(file: self, entryID: 0)
    }

    /// The storage or stream with directory entry `entryID`. This can be an entry that is not in the
    /// directory tree (for example, an orphaned entry in a damaged file), as long as it is valid.
    public func getStorage(entryID: UInt32) throws -> CompoundFileStorage {
        let error: CompoundFileError? = withDirectory { directory in
            guard clampedInt(entryID) < directory.count else {
                return .invalidEntryID(entryID: entryID)
            }
            return entryID == 0 ? nil : directory.validationError(entryID)
        }
        if let error = error {
            throw error
        }
        return CompoundFileStorage(file: self, entryID: entryID)
    }

    /// The storage or stream at `path`: names separated by "/", relative to the root storage. Names are
    /// matched as `CompoundFileStorage.subscript(_:)` matches them.
    public func storage(atPath path: String) -> CompoundFileStorage? {
        return rootStorage.storage(atPath: path)
    }

    /// Whether directory entry `entryID` can be reached from the root storage through the directory tree.
    /// This walks the tree, so it takes time in proportion to the number of entries; `validate()` reports
    /// every unreachable entry at once.
    public func isReachable(entryID: UInt32) -> Bool {
        if entryID == 0 {
            return true
        }
        return withDirectory { directory in
            guard directory.contains(entryID) else {
                return false
            }
            var visitedStorages = BitSet(count: directory.count)
            visitedStorages[0] = true
            var queue: [UInt32] = [0]
            while let storageID = queue.popLast() {
                for id in CompoundFile.childIDs(of: storageID, in: directory) {
                    if id == entryID {
                        return true
                    }
                    if directory.isStorage(id) && visitedStorages.insert(Int(id)) {
                        queue.append(id)
                    }
                }
            }
            return false
        }
    }

    // MARK: - Low-level access

    /// Directory entry `entryID`, with every field as stored. Any entry in the directory sectors can be read,
    /// including unallocated entries and entries that are not in the directory tree.
    public func directoryEntry(_ entryID: UInt32) throws -> CompoundFileDirectoryEntry {
        guard let entry = withDirectory({ $0.entry(entryID) }) else {
            throw CompoundFileError.invalidEntryID(entryID: entryID)
        }
        return entry
    }

    /// Every directory entry in the directory sectors, including unallocated ones.
    public var directoryEntries: [CompoundFileDirectoryEntry] {
        return withDirectory { directory in
            (0..<directory.count).map { directory.entry(UInt32($0))! }
        }
    }

    /// FAT entry `sector`: the next sector in its chain, or a special value (see `CompoundFileSector`).
    /// FREESECT for entries the FAT does not cover.
    public func fatEntry(_ sector: UInt32) -> UInt32 {
        return withFAT { $0.entry(sector) }
    }

    /// Mini FAT entry `miniSector`: the next mini sector in its chain, or a special value.
    public func miniFATEntry(_ miniSector: UInt32) -> UInt32 {
        return withMiniFAT { $0.entry(miniSector) }
    }

    /// [MS-CFB] 2.3 The FAT, from the sectors in `fatSectorLocations`: at least `sectorCount` entries, so
    /// every sector in the file is covered. Entries in missing FAT sectors read as FREESECT.
    public var fat: [UInt32] {
        return withFAT { fat in
            (0..<(fatSectorLocations.count * sectorSize / 4)).map { fat.entry(UInt32($0)) }
        }
    }

    /// [MS-CFB] 2.4 The whole Mini FAT, as far as it covers the mini stream.
    public var miniFAT: [UInt32] {
        return withMiniFAT { miniFAT in
            (0..<miniFAT.count).map { miniFAT.entry(UInt32($0)) }
        }
    }

    /// The sectors in the file that the FAT marks as free (FREESECT). In a forensic examination these can
    /// hold data left over from deleted streams.
    public var freeSectorLocations: [UInt32] {
        return withFAT { fat in
            (0..<UInt32(sectorCount)).filter { fat.entry($0) == CompoundFileSector.FREESECT }
        }
    }

    /// The bytes of sector `sector`. If the file ends part way through it, the missing bytes are zeroes.
    /// Throws `sectorOutOfRange` if the sector is not in the file.
    public func readSector(_ sector: UInt32) throws -> Data {
        guard clampedInt(sector) < sectorCount else {
            throw CompoundFileError.sectorOutOfRange(sector: sector)
        }
        return copy(fileOffset: (Int(sector) + 1) * sectorSize, count: sectorSize)
    }

    /// The bytes of mini sector `miniSector`. Throws `sectorOutOfRange` if it is not in the mini stream.
    public func readMiniSector(_ miniSector: UInt32) throws -> Data {
        guard clampedInt(miniSector) < miniSectorCapacity else {
            throw CompoundFileError.sectorOutOfRange(sector: miniSector)
        }
        return copy(fileOffset: miniSectorOffset(miniSector), count: miniSectorSize)
    }

    /// The chain of sectors (or mini sectors, if `mini`) that starts at `start`, up to ENDOFCHAIN. Throws if
    /// the chain leaves the file (or mini stream), is cyclic, or ends with anything but ENDOFCHAIN.
    public func sectorChain(start: UInt32, mini: Bool) throws -> [UInt32] {
        return try withChains { chains in
            var result = [UInt32]()
            try chains.walk(start: start, mini: mini, units: nil) { _, sector in
                result.append(sector)
            }
            return result
        }
    }

    // MARK: - Reading streams

    /// Throws if `count` bytes from `offset` are not in the stream with entry `entryID`, or if the stream is
    /// larger than the file (or mini stream) could hold.
    internal func checkRead(entryID: UInt32, offset: Int, count: Int) throws {
        try withDirectory { directory in
            try checkRead(directory: directory, entryID: entryID, offset: offset, count: count)
        }
    }

    private func checkRead(directory: DirectoryView, entryID: UInt32, offset: Int, count: Int) throws {
        let streamSize = directory.streamSize(entryID)
        guard offset >= 0, count >= 0, UInt64(offset) + UInt64(count) <= streamSize else {
            throw CompoundFileError.invalidRange(offset: offset, count: count, streamSize: streamSize)
        }
        let mini = directory.usesMiniStream(entryID, cutoff: miniStreamCutoffSize)
        let capacity = mini ? UInt64(miniSectorCapacity) * UInt64(miniSectorSize) : UInt64(sectorCount) * UInt64(sectorSize)
        guard streamSize <= capacity else {
            throw CompoundFileError.streamTooLarge(streamSize: streamSize)
        }
    }

    /// Reads `count` bytes from `offset` in the stream with entry `entryID` into `buffer`.
    internal func read(entryID: UInt32, offset: Int, count: Int, into buffer: UnsafeMutableRawBufferPointer) throws {
        try withChains { chains in
            let directory = chains.directory
            precondition(count <= buffer.count)
            try checkRead(directory: directory, entryID: entryID, offset: offset, count: count)
            guard count > 0 else {
                return
            }
            let streamSize = directory.streamSize(entryID)
            let mini = directory.usesMiniStream(entryID, cutoff: miniStreamCutoffSize)
            let unit = mini ? miniSectorSize : sectorSize

            let firstUnit = offset / unit
            let lastUnit = (offset + count - 1) / unit
            let end = offset + count
            let bytes = chains.file.bytes

            // Copy runs of consecutive sectors with one copy each.
            var runStart = -1, runLength = 0, runDestination = 0
            var destination = 0
            func flush() {
                guard runLength > 0 else {
                    return
                }
                // Only the file's last sector can be partial: the bytes past the end are zeroes.
                let available = max(0, min(runLength, bytes.count - runStart))
                if available > 0 {
                    UnsafeMutableRawBufferPointer(rebasing: buffer[runDestination..<(runDestination + available)])
                        .copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[runStart..<(runStart + available)]))
                }
                if available < runLength {
                    UnsafeMutableRawBufferPointer(rebasing: buffer[(runDestination + available)..<(runDestination + runLength)])
                        .initializeMemory(as: UInt8.self, repeating: 0)
                }
            }

            try chains.walk(start: directory.startSector(entryID), mini: mini, units: lastUnit + 1, streamSize: streamSize) { index, sector in
                guard index >= firstUnit else {
                    return
                }
                let from = index == firstUnit ? offset - index * unit : 0
                let to = index == lastUnit ? end - index * unit : unit
                let fileOffset = (mini ? chains.miniSectorOffset(sector) : chains.file.sectorOffset(sector)) + from
                if fileOffset == runStart + runLength {
                    runLength += to - from
                } else {
                    flush()
                    runStart = fileOffset
                    runLength = to - from
                    runDestination = destination
                }
                destination += to - from
            }
            flush()
        }
    }

    // MARK: - Children

    /// The children of `storageID`, in directory order.
    internal func childIDs(of storageID: UInt32) -> [UInt32] {
        childIndexLock.lock()
        let cached = childIDs[storageID]
        childIndexLock.unlock()
        if let cached = cached {
            return cached
        }

        let ids = withDirectory { CompoundFile.childIDs(of: storageID, in: $0) }

        childIndexLock.lock()
        childIDs[storageID] = ids
        childIndexLock.unlock()
        return ids
    }

    /// The first child of `storageID` with each name.
    internal func childrenByName(of storageID: UInt32) -> [String: UInt32] {
        childIndexLock.lock()
        let cached = childrenByName[storageID]
        childIndexLock.unlock()
        if let cached = cached {
            return cached
        }

        let ids = childIDs(of: storageID)
        let byName: [String: UInt32] = withDirectory { directory in
            var result = [String: UInt32](minimumCapacity: ids.count)
            for id in ids {
                let name = directory.name(id)
                if result[name] == nil {
                    result[name] = id
                }
            }
            return result
        }

        childIndexLock.lock()
        childrenByName[storageID] = byName
        childIndexLock.unlock()
        return byName
    }

    /// Calls `body` with `name`'s UTF-16 code units, or with nil if it has more than an entry's name can hold.
    private static func withNameUnits<T>(_ name: String, _ body: (UnsafeBufferPointer<UInt16>?) -> T) -> T {
        let capacity = 32
#if compiler(>=5.6)
        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: capacity) { units in
            var count = 0
            // Most names are ASCII, whose UTF-8 is quicker to go through than its UTF-16.
            let isASCII = name.utf8.withContiguousStorageIfAvailable { characters -> Bool in
                guard characters.count <= capacity else {
                    return false
                }
                for character in characters {
                    guard character < 0x80 else {
                        return false
                    }
                    units[count] = UInt16(character)
                    count += 1
                }
                return true
            }
            if isASCII != true {
                count = 0
                for unit in name.utf16 {
                    guard count < capacity else {
                        return body(nil)
                    }
                    units[count] = unit
                    count += 1
                }
            }
            return body(UnsafeBufferPointer(rebasing: units[0..<count]))
        }
#else
        let units = Array(name.utf16)
        return units.count > capacity ? body(nil) : units.withUnsafeBufferPointer { body($0) }
#endif
    }

    /// The child of `storageID` named `name`: exactly, or failing that, ignoring case.
    internal func child(of storageID: UInt32, named name: String) -> UInt32? {
        // Search the red-black tree first: for a well-formed file this finds the child without building
        // anything. The tree may not be sorted correctly, so a miss falls back to all the children.
        let found: UInt32? = CompoundFile.withNameUnits(name) { query in
            guard let query = query else {
                return nil
            }
            return withDirectory { directory in
                guard directory.contains(storageID) else {
                    return nil
                }
                var id = directory.child(storageID)
                var steps = 0
                while id != CompoundFileStreamID.NOSTREAM && directory.contains(id) && steps < directory.count {
                    let (order, exact) = directory.compareName(query, with: id)
                    if order == 0 {
                        return exact && directory.isValidChild(id) ? id : nil
                    }
                    id = order < 0 ? directory.leftSibling(id) : directory.rightSibling(id)
                    steps += 1
                }
                return nil
            }
        }
        if let found = found {
            return found
        }
        if let id = childrenByName(of: storageID)[name] {
            return id
        }
        return uppercasedChildIndex(of: storageID)[name.uppercased()]
    }

    private func uppercasedChildIndex(of storageID: UInt32) -> [String: UInt32] {
        childIndexLock.lock()
        let cached = uppercasedChildIndexes[storageID]
        childIndexLock.unlock()
        if let cached = cached {
            return cached
        }

        let ids = childIDs(of: storageID)
        let uppercased: [String: UInt32] = withDirectory { directory in
            var result = [String: UInt32](minimumCapacity: ids.count)
            for id in ids {
                let name = directory.name(id).uppercased()
                if result[name] == nil {
                    result[name] = id
                }
            }
            return result
        }

        childIndexLock.lock()
        uppercasedChildIndexes[storageID] = uppercased
        childIndexLock.unlock()
        return uppercased
    }

    /// The children of `storageID`: an in-order walk of the red-black tree under its child, which gives
    /// the children in directory order. References that are out of range, seen before, or to unallocated or
    /// root entries are not followed. Entries that are not valid storages or streams are left out, but their
    /// siblings are still followed: a damaged entry shouldn't hide the valid entries beneath it.
    internal static func childIDs(of storageID: UInt32, in directory: DirectoryView) -> [UInt32] {
        guard directory.contains(storageID) else {
            return []
        }
        let type = directory.objectType(storageID)
        guard type == CompoundFileObjectType.rootStorageObject.rawValue || type == CompoundFileObjectType.storageObject.rawValue else {
            return []
        }

        var seen = BitSet(count: directory.count)
        seen[Int(storageID)] = true
        func follow(_ id: UInt32) -> UInt32? {
            guard id != CompoundFileStreamID.NOSTREAM, directory.contains(id), seen.insert(Int(id)) else {
                return nil
            }
            let type = directory.objectType(id)
            guard type != CompoundFileObjectType.unknownOrUnallocated.rawValue && type != CompoundFileObjectType.rootStorageObject.rawValue else {
                return nil
            }
            return id
        }

        var ids = [UInt32]()
        var stack = [UInt32]()
        var next = follow(directory.child(storageID))
        while next != nil || !stack.isEmpty {
            while let id = next {
                stack.append(id)
                next = follow(directory.leftSibling(id))
            }
            let id = stack.removeLast()
            if directory.isValidChild(id) {
                ids.append(id)
            }
            next = follow(directory.rightSibling(id))
        }
        return ids
    }

    // MARK: - Views

    internal func withFile<T>(_ body: (FileBytes) throws -> T) rethrows -> T {
        return try fileData.withUnsafeBytes { bytes in
            try body(FileBytes(bytes: bytes, sectorSize: sectorSize, sectorCount: sectorCount, majorVersion: majorVersion))
        }
    }

    internal func withFAT<T>(_ body: (FATView) throws -> T) rethrows -> T {
        return try withFile { try body(FATView(file: $0, locations: fatSectorLocations)) }
    }

    internal func withMiniFAT<T>(_ body: (MiniFATView) throws -> T) rethrows -> T {
        return try withFile { file in
            try body(MiniFATView(file: file, locations: miniFATSectorLocations, capacity: miniSectorCapacity))
        }
    }

    internal func withDirectory<T>(_ body: (DirectoryView) throws -> T) rethrows -> T {
        return try withFile { try body(DirectoryView(file: $0, sectors: directorySectorLocations)) }
    }

    internal func withChains<T>(_ body: (ChainView) throws -> T) rethrows -> T {
        return try withFile { file in
            try body(ChainView(
                file: file,
                fat: FATView(file: file, locations: fatSectorLocations),
                miniFAT: MiniFATView(file: file, locations: miniFATSectorLocations, capacity: miniSectorCapacity),
                directory: DirectoryView(file: file, sectors: directorySectorLocations),
                miniStreamSectors: miniStreamSectorLocations))
        }
    }

    internal func miniSectorOffset(_ miniSector: UInt32) -> Int {
        let position = Int(miniSector) * miniSectorSize
        return (Int(miniStreamSectorLocations[position / sectorSize]) + 1) * sectorSize + position % sectorSize
    }

    internal func copy(fileOffset: Int, count: Int) -> Data {
        var result = Data(count: count)
        let available = max(0, min(count, fileData.count - fileOffset))
        if available > 0 {
            result.withUnsafeMutableBytes { destination in
                fileData.withUnsafeBytes { bytes in
                    UnsafeMutableRawBufferPointer(rebasing: destination[0..<available])
                        .copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[fileOffset..<(fileOffset + available)]))
                }
            }
        }
        return result
    }

    /// Follows a chain of structural sectors (DIFAT, directory, Mini FAT, mini stream) leniently: stops at
    /// ENDOFCHAIN or after `stopAfter` sectors, or, with a warning, at a value that is not a sector in the
    /// file, or before the first sector that would repeat.
    internal static func followStructureChain(start: UInt32, chain: CompoundFileWarning.Chain, sectorCount: Int,
                                             stopAfter: Int = .max, warnings: inout [CompoundFileWarning],
                                             next: (UInt32) -> UInt32) -> [UInt32] {
        let isSector = { (sector: UInt32) in sector <= CompoundFileSector.MAXREGSECT && clampedInt(sector) < sectorCount }
        // A chain of distinct sectors can't be longer than the file, so any longer chain repeats.
        let limit = min(stopAfter, sectorCount + 1)
        let repeatAt = firstRepeat(start: start, limit: limit, isNode: isSector, next: next)

        var result = [UInt32]()
        var sector = start
        while result.count < limit && sector != CompoundFileSector.ENDOFCHAIN {
            if let repeatAt = repeatAt, result.count == repeatAt.index {
                warnings.append(.chainCycle(chain: chain, sector: sector))
                break
            }
            guard isSector(sector) else {
                if let last = result.last {
                    if sector <= CompoundFileSector.MAXREGSECT {
                        warnings.append(.chainSectorOutOfRange(chain: chain, sector: sector))
                    } else {
                        warnings.append(.chainEndedUnexpectedly(chain: chain, sector: last, value: sector))
                    }
                } else if sector != CompoundFileSector.FREESECT {
                    // A chain that never started is only worth a warning if it points somewhere invalid.
                    warnings.append(.chainSectorOutOfRange(chain: chain, sector: sector))
                }
                break
            }
            result.append(sector)
            sector = next(sector)
        }
        return result
    }

    /// The index and value of the first node that repeats an earlier node, among the first `limit` nodes of
    /// the sequence start, next(start), ..., which ends at the first node that is not `isNode`. Uses Brent's
    /// cycle detection: O(limit) time and no memory.
    internal static func firstRepeat(start: UInt32, limit: Int, isNode: (UInt32) -> Bool,
                                     next: (UInt32) -> UInt32) -> (index: Int, sector: UInt32)? {
        guard limit > 1, isNode(start) else {
            return nil
        }

        // Phase 1: find the cycle's length. If the first repeat is within `limit` nodes, Brent's algorithm
        // finds the cycle before the hare passes node 4 * limit.
        let maxHareIndex = limit > Int.max / 8 ? Int.max : 4 * limit + 4
        var power = 1
        var lambda = 1
        var tortoise = start
        var hare = next(start)
        var hareIndex = 1
        while hare != tortoise {
            guard isNode(hare), hareIndex < maxHareIndex else {
                return nil
            }
            if power == lambda {
                tortoise = hare
                power *= 2
                lambda = 0
            }
            hare = next(hare)
            hareIndex += 1
            lambda += 1
        }

        // Phase 2: find where the cycle starts.
        tortoise = start
        hare = start
        for _ in 0..<lambda {
            hare = next(hare)
        }
        var mu = 0
        while tortoise != hare {
            tortoise = next(tortoise)
            hare = next(hare)
            mu += 1
        }

        let index = mu + lambda
        return index < limit ? (index, tortoise) : nil
    }

    /// The directory tree, one entry per line, with each stream's size.
    public var description: String {
        return rootStorage.description
    }
}

#if compiler(>=5.5)
extension CompoundFile: @unchecked Sendable {}
#endif
