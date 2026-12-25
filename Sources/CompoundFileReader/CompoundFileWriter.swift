//
//  CompoundFileWriter.swift
//
//
//  Created by Hugh Bellamy on 19/12/2026.
//

import DataStream
import Foundation
import WindowsDataTypes

/// Writes a compound file: a tree of storages (folders) and streams (files) under a root storage.
///
/// Build the tree in ``root``, then call ``data()`` or ``write(to:)``.
///
/// ```swift
/// var writer = CompoundFileWriter()
/// writer.root.addStream("__properties_version1.0", data: properties)
/// writer.root.addStorage("__recip_version1.0_#00000000") { recipient in
///     recipient.addStream("__substg1.0_3001001F", data: name)
/// }
/// let data = try writer.data()
/// ```
///
/// The same tree always gives the same bytes. Times that aren't set are written as zero.
public struct CompoundFileWriter: Sendable {
    /// The version of the file format to write.
    public enum Version: UInt16, Sendable {
        /// Version 3, with 512-byte sectors. Most compound files, including .msg files, use this version. Each stream
        /// can hold at most 2 GB.
        case version3 = 3

        /// Version 4, with 4096-byte sectors.
        case version4 = 4
    }

    /// The version of the file format to write.
    public var version: Version

    /// The root storage, which holds everything in the file.
    public var root: Storage

    /// Creates a writer for an empty file.
    public init(version: Version = .version3, root: Storage = Storage()) {
        self.version = version
        self.root = root
    }

    /// Creates a writer holding a copy of every storage and stream in `file`, in the same version.
    ///
    /// Throws an error if one of the file's streams can't be read, if a storage is in the directory tree more than once,
    /// as in a damaged file whose storage contains itself, or if storages are nested more than 512 levels deep.
    public init(copying file: CompoundFile) throws {
        self.version = file.majorVersion == 4 ? .version4 : .version3
        self.root = try Storage(copying: file.rootStorage)
    }

    /// The compound file.
    ///
    /// Throws a ``CompoundFileWriterError`` if a name isn't allowed, a stream is too large for the version, or the
    /// file would be too large.
    public func data() throws -> Data {
        let layout = try Layout(writer: self)
        return layout.write()
    }

    /// Writes the compound file to `url`, replacing any file there.
    public func write(to url: URL) throws {
        try data().write(to: url, options: .atomic)
    }
}

// MARK: - Storages and streams

extension CompoundFileWriter {
    /// A storage or a stream.
    public enum Entry: Sendable {
        /// A stream, holding bytes.
        case stream(Data)

        /// A storage, holding further storages and streams.
        case storage(Storage)

        /// The stream's bytes, or nil if this is a storage.
        public var data: Data? {
            if case let .stream(data) = self {
                return data
            }
            return nil
        }

        /// The storage, or nil if this is a stream.
        public var storage: Storage? {
            if case let .storage(storage) = self {
                return storage
            }
            return nil
        }
    }

    /// A storage: a folder of storages and streams.
    ///
    /// Names are compared as [MS-CFB] compares them, ignoring case, so `storage["Data"]` and `storage["DATA"]` are the
    /// same entry. A name has 1 to 31 UTF-16 code units, and can't contain "/", "\\", ":" or "!".
    public struct Storage: Sendable {
        /// The storage's class ID. Most storages leave this as zero.
        public var clsid: GUID

        /// Flags that the application that writes the file defines.
        public var stateBits: UInt32

        /// When the storage was created, or nil to leave it unrecorded. The root storage's creation time is always
        /// written as zero, as [MS-CFB] requires.
        public var creationTime: Date?

        /// When the storage was last modified, or nil to leave it unrecorded.
        public var modifiedTime: Date?

        private var children: [Name: Child] = [:]

        /// Creates an empty storage.
        public init(clsid: GUID = GUID.null, stateBits: UInt32 = 0, creationTime: Date? = nil, modifiedTime: Date? = nil) {
            self.clsid = clsid
            self.stateBits = stateBits
            self.creationTime = creationTime
            self.modifiedTime = modifiedTime
        }

        /// Creates a copy of `storage` from a compound file, with all its storages and streams.
        ///
        /// Throws an error if one of its streams can't be read, if a storage is in the directory tree under it more than
        /// once, as in a damaged file whose storage contains itself, or if storages are nested more than 512 levels deep.
        public init(copying storage: CompoundFileStorage) throws {
            // Every storage comes after the one that holds it, so going backwards copies what it holds first.
            var storages = [(storage: storage, children: storage.orderedChildren, level: 0)]
            var indices = [storage.entryID: 0]
            var next = 0
            while next < storages.count {
                for child in storages[next].children where !child.isStream {
                    guard indices.updateValue(storages.count, forKey: child.entryID) == nil else {
                        throw CompoundFileError.repeatedStorage(entryID: child.entryID)
                    }
                    let level = storages[next].level + 1
                    guard level <= 512 else {
                        throw CompoundFileError.storagesTooDeep(entryID: child.entryID)
                    }
                    storages.append((child, child.orderedChildren, level))
                }
                next += 1
            }

            var copies = [Storage?](repeating: nil, count: storages.count)
            for index in storages.indices.reversed() {
                let (original, children, _) = storages[index]
                var copy = Storage(clsid: original.clsid, stateBits: original.stateBits, creationTime: original.creationTime, modifiedTime: original.modifiedTime)
                for child in children {
                    if child.isStream {
                        copy[child.name] = .stream(try child.readData())
                    } else {
                        let childIndex = indices[child.entryID]!
                        copy[child.name] = .storage(copies[childIndex]!)
                        copies[childIndex] = nil
                    }
                }
                copies[index] = copy
            }
            self = copies[0]!
        }

        /// The storage or stream named `name`, ignoring case. Setting an entry replaces any entry with that name, and
        /// setting nil removes it.
        public subscript(name: String) -> Entry? {
            get {
                return children[Name(name)]?.entry
            }
            set {
                let key = Name(name)
                if let newValue = newValue {
                    children[key] = Child(name: name, entry: newValue)
                } else {
                    children[key] = nil
                }
            }
        }

        /// Adds a stream named `name` holding `data`, replacing any entry with that name.
        public mutating func addStream(_ name: String, data: Data) {
            self[name] = .stream(data)
        }

        /// Adds an empty storage named `name`, replacing any entry with that name, and calls `build` to fill it.
        public mutating func addStorage(_ name: String, clsid: GUID = GUID.null, _ build: (inout Storage) throws -> Void) rethrows {
            var storage = Storage(clsid: clsid)
            try build(&storage)
            self[name] = .storage(storage)
        }

        /// Adds `storage` named `name`, replacing any entry with that name. Without `storage`, adds an empty storage.
        public mutating func addStorage(_ name: String, _ storage: Storage = Storage()) {
            self[name] = .storage(storage)
        }

        /// The names of the storage's entries, in the order they're written: by length, then by uppercase name.
        public var names: [String] {
            return sortedChildren.map(\.name)
        }

        /// The number of storages and streams in this storage, not counting those inside them.
        public var count: Int {
            return children.count
        }

        /// Whether the storage holds no storages or streams.
        public var isEmpty: Bool {
            return children.isEmpty
        }

        fileprivate var sortedChildren: [Child] {
            return children.sorted { $0.key < $1.key }.map(\.value)
        }

        fileprivate struct Child: Sendable {
            var name: String
            var entry: Entry
        }
    }
}

/// A name as [MS-CFB] 2.6.4 compares names: each code point uppercased with the simple mapping, in UTF-16. Names are
/// ordered by length, then by code unit.
private struct Name: Hashable, Comparable, Sendable {
    let units: [UInt16]

    init(_ name: String) {
        units = CompoundFile.comparableName(name)
    }

    static func < (lhs: Name, rhs: Name) -> Bool {
        return CompoundFile.isOrdered(lhs.units, rhs.units)
    }
}

/// An error in a ``CompoundFileWriter``'s storages or streams.
public enum CompoundFileWriterError: Error, Hashable, Sendable, CustomStringConvertible {
    /// The entry at `path` has a name that's empty, longer than 31 UTF-16 code units, or contains "/", "\\", ":" or "!".
    case invalidName(path: String)

    /// The stream at `path` holds more than 2 GB, the most a version 3 file allows. Write version 4 instead.
    case streamTooLarge(path: String, size: Int)

    /// The file would have more sectors than the format can number.
    case fileTooLarge

    public var description: String {
        switch self {
        case let .invalidName(path):
            return "The name of \"\(path)\" is empty, longer than 31 characters, or contains \"/\", \"\\\", \":\" or \"!\"."
        case let .streamTooLarge(path, size):
            return "The stream \"\(path)\" holds \(size) bytes, more than the 2 GB a version 3 file allows."
        case .fileTooLarge:
            return "The file would have more sectors than the format can number."
        }
    }
}

// MARK: - Writing

/// Where everything in the file goes. Sectors are laid out in this order after the header: streams of 4096 bytes or
/// more, the mini stream holding the smaller streams, the Mini FAT, the directory, the FAT and the DIFAT. Each stream is
/// in consecutive sectors.
private struct Layout {
    struct Node {
        var name: [UInt16]
        var objectType: CompoundFileObjectType
        var clsid = GUID.null
        var stateBits: UInt32 = 0
        var creationTime = FILETIME(rawValue: 0)
        var modifiedTime = FILETIME(rawValue: 0)
        var data = Data()
        var leftSibling = CompoundFileStreamID.NOSTREAM
        var rightSibling = CompoundFileStreamID.NOSTREAM
        var child = CompoundFileStreamID.NOSTREAM
        var color = ColorFlag.black
        var startSector: UInt32 = 0
        var size: UInt64 = 0
    }

    static let miniStreamCutoff = 4096
    static let miniSectorSize = 64

    let version: CompoundFileWriter.Version
    let sectorSize: Int
    var nodes: [Node] = []

    var bigStreamSectors = 0
    var miniSectorCount = 0
    var miniStreamSectors = 0
    var miniFATSectors = 0
    var directorySectors = 0
    var fatSectors = 0
    var difatSectors = 0

    init(writer: CompoundFileWriter) throws {
        version = writer.version
        sectorSize = writer.version == .version3 ? 512 : 4096
        try addNodes(writer.root)
        try allocate()
    }

    var entriesPerSector: Int { sectorSize / 4 }
    var miniStreamStart: Int { bigStreamSectors }
    var miniFATStart: Int { miniStreamStart + miniStreamSectors }
    var directoryStart: Int { miniFATStart + miniFATSectors }
    var fatStart: Int { directoryStart + directorySectors }
    var difatStart: Int { fatStart + fatSectors }
    var sectorCount: Int { difatStart + difatSectors }
    var headerSize: Int { sectorSize }
    var fileSize: Int { headerSize + sectorCount * sectorSize }

    // MARK: Directory

    /// Makes a directory entry for every storage and stream. The root is entry 0, and each storage's children have
    /// consecutive IDs, in sorted order.
    private mutating func addNodes(_ root: CompoundFileWriter.Storage) throws {
        var rootNode = Node(name: Array("Root Entry".utf16), objectType: .rootStorageObject)
        rootNode.clsid = root.clsid
        rootNode.stateBits = root.stateBits
        rootNode.modifiedTime = Layout.fileTime(root.modifiedTime)
        nodes.append(rootNode)

        var queue: [(id: Int, path: String, storage: CompoundFileWriter.Storage)] = [(0, "", root)]
        var next = 0
        while next < queue.count {
            let (parentID, parentPath, storage) = queue[next]
            next += 1

            let children = storage.sortedChildren
            let firstID = nodes.count
            for child in children {
                let path = parentPath.isEmpty ? child.name : parentPath + "/" + child.name
                let name = Array(child.name.utf16)
                guard !name.isEmpty, name.count <= 31, !child.name.contains(where: { "/\\:!".contains($0) }) else {
                    throw CompoundFileWriterError.invalidName(path: path)
                }

                switch child.entry {
                case let .stream(data):
                    if version == .version3 && UInt64(data.count) > 0x8000_0000 {
                        throw CompoundFileWriterError.streamTooLarge(path: path, size: data.count)
                    }
                    var node = Node(name: name, objectType: .streamObject)
                    node.data = data
                    node.size = UInt64(data.count)
                    nodes.append(node)
                case let .storage(child):
                    var node = Node(name: name, objectType: .storageObject)
                    node.clsid = child.clsid
                    node.stateBits = child.stateBits
                    node.creationTime = Layout.fileTime(child.creationTime)
                    node.modifiedTime = Layout.fileTime(child.modifiedTime)
                    queue.append((nodes.count, path, child))
                    nodes.append(node)
                }
            }
            guard nodes.count <= Int(CompoundFileStreamID.MAXREGSID) else {
                throw CompoundFileWriterError.fileTooLarge
            }
            nodes[parentID].child = buildTree(firstID..<nodes.count)
        }
    }

    /// Links `ids`, which are in sorted order, into a red-black tree and returns its root.
    ///
    /// The tree is balanced by taking the middle entry as the root of each subtree. Every level is then full except the
    /// deepest, so colouring the deepest level red and the rest black meets the red-black rules.
    private mutating func buildTree(_ ids: Range<Int>) -> UInt32 {
        guard !ids.isEmpty else {
            return CompoundFileStreamID.NOSTREAM
        }
        let deepestLevel = Int.bitWidth - ids.count.leadingZeroBitCount - 1
        return link(ids, level: 0, redLevel: deepestLevel)
    }

    private mutating func link(_ ids: Range<Int>, level: Int, redLevel: Int) -> UInt32 {
        guard !ids.isEmpty else {
            return CompoundFileStreamID.NOSTREAM
        }
        let middle = ids.lowerBound + ids.count / 2
        nodes[middle].leftSibling = link(ids.lowerBound..<middle, level: level + 1, redLevel: redLevel)
        nodes[middle].rightSibling = link((middle + 1)..<ids.upperBound, level: level + 1, redLevel: redLevel)
        nodes[middle].color = level == redLevel && level > 0 ? .red : .black
        return UInt32(middle)
    }

    // MARK: Sectors

    private mutating func allocate() throws {
        let unit = Layout.miniSectorSize
        for index in nodes.indices where nodes[index].objectType == .streamObject {
            let size = nodes[index].data.count
            if size == 0 {
                nodes[index].startSector = CompoundFileSector.ENDOFCHAIN
            } else if size < Layout.miniStreamCutoff {
                nodes[index].startSector = UInt32(miniSectorCount)
                miniSectorCount += (size + unit - 1) / unit
            } else {
                nodes[index].startSector = UInt32(bigStreamSectors)
                bigStreamSectors += (size + sectorSize - 1) / sectorSize
            }
        }

        let miniStreamSize = miniSectorCount * unit
        miniStreamSectors = (miniStreamSize + sectorSize - 1) / sectorSize
        miniFATSectors = (miniSectorCount + entriesPerSector - 1) / entriesPerSector
        let entriesPerDirectorySector = sectorSize / Int(CompoundFileDirectoryEntry.size)
        directorySectors = (nodes.count + entriesPerDirectorySector - 1) / entriesPerDirectorySector

        nodes[0].startSector = miniSectorCount == 0 ? CompoundFileSector.ENDOFCHAIN : UInt32(miniStreamStart)
        nodes[0].size = UInt64(miniStreamSize)

        // The FAT has an entry for every sector, including its own and the DIFAT's. The header lists the first 109 FAT
        // sectors, and each DIFAT sector lists one fewer than it has entries, as its last entry links to the next.
        let otherSectors = bigStreamSectors + miniStreamSectors + miniFATSectors + directorySectors
        fatSectors = (otherSectors + entriesPerSector - 1) / entriesPerSector
        while true {
            difatSectors = fatSectors > 109 ? (fatSectors - 109 + entriesPerSector - 2) / (entriesPerSector - 1) : 0
            if fatSectors * entriesPerSector >= otherSectors + fatSectors + difatSectors {
                break
            }
            fatSectors += 1
        }
        guard sectorCount <= Int(CompoundFileSector.MAXREGSECT) else {
            throw CompoundFileWriterError.fileTooLarge
        }
    }

    // MARK: Bytes

    func write() -> Data {
        var output = OutputDataStream(capacity: fileSize)
        writeHeader(to: &output)

        // Streams of 4096 bytes or more, each in its own sectors.
        for node in nodes where node.objectType == .streamObject && node.data.count >= Layout.miniStreamCutoff {
            output.write(node.data)
            output.writeZeros(toMultipleOf: sectorSize)
        }

        // The mini stream. It starts on a sector boundary, so each small stream starts on a mini sector boundary.
        for node in nodes where node.objectType == .streamObject && node.data.count > 0 && node.data.count < Layout.miniStreamCutoff {
            output.write(node.data)
            output.writeZeros(toMultipleOf: Layout.miniSectorSize)
        }
        output.writeZeros(toMultipleOf: sectorSize)

        // The Mini FAT.
        var miniFAT = [UInt32](repeating: CompoundFileSector.FREESECT, count: miniFATSectors * entriesPerSector)
        for node in nodes where node.objectType == .streamObject && node.data.count > 0 && node.data.count < Layout.miniStreamCutoff {
            Layout.chain(start: Int(node.startSector), count: (node.data.count + Layout.miniSectorSize - 1) / Layout.miniSectorSize, in: &miniFAT)
        }
        output.write(miniFAT, endianess: .littleEndian)

        // The directory, filled to the end of its last sector with unallocated entries.
        for node in nodes {
            writeEntry(node, to: &output)
        }
        let unusedEntries = directorySectors * (sectorSize / Int(CompoundFileDirectoryEntry.size)) - nodes.count
        for _ in 0..<unusedEntries {
            output.write(repeating: 0, count: 68)
            output.write([CompoundFileStreamID.NOSTREAM, CompoundFileStreamID.NOSTREAM, CompoundFileStreamID.NOSTREAM], endianess: .littleEndian)
            output.write(repeating: 0, count: 48)
        }

        // The FAT.
        var fat = [UInt32](repeating: CompoundFileSector.FREESECT, count: fatSectors * entriesPerSector)
        for node in nodes where node.objectType == .streamObject && node.data.count >= Layout.miniStreamCutoff {
            Layout.chain(start: Int(node.startSector), count: (node.data.count + sectorSize - 1) / sectorSize, in: &fat)
        }
        Layout.chain(start: miniStreamStart, count: miniStreamSectors, in: &fat)
        Layout.chain(start: miniFATStart, count: miniFATSectors, in: &fat)
        Layout.chain(start: directoryStart, count: directorySectors, in: &fat)
        for sector in fatStart..<difatStart {
            fat[sector] = CompoundFileSector.FATSECT
        }
        for sector in difatStart..<sectorCount {
            fat[sector] = CompoundFileSector.DIFSECT
        }
        output.write(fat, endianess: .littleEndian)

        // The DIFAT: the FAT sectors that the header has no room for.
        if difatSectors > 0 {
            var difat = [UInt32](repeating: CompoundFileSector.FREESECT, count: difatSectors * entriesPerSector)
            var fatSector = fatStart + 109
            for index in 0..<difatSectors {
                let base = index * entriesPerSector
                for slot in 0..<(entriesPerSector - 1) where fatSector < difatStart {
                    difat[base + slot] = UInt32(fatSector)
                    fatSector += 1
                }
                difat[base + entriesPerSector - 1] = index == difatSectors - 1 ? CompoundFileSector.ENDOFCHAIN : UInt32(difatStart + index + 1)
            }
            output.write(difat, endianess: .littleEndian)
        }

        precondition(output.count == fileSize, "Wrote \(output.count) bytes, expected \(fileSize)")
        return output.takeData()
    }

    private func writeHeader(to output: inout OutputDataStream) {
        output.write(0xE11AB1A1E011CFD0 as UInt64, endianess: .littleEndian)
        output.write(repeating: 0, count: 16)
        output.write(0x003E as UInt16, endianess: .littleEndian)
        output.write(version.rawValue, endianess: .littleEndian)
        output.write(0xFFFE as UInt16, endianess: .littleEndian)
        output.write(version == .version3 ? 0x0009 : 0x000C as UInt16, endianess: .littleEndian)
        output.write(0x0006 as UInt16, endianess: .littleEndian)
        output.write(repeating: 0, count: 6)
        output.write(version == .version3 ? 0 : UInt32(directorySectors), endianess: .littleEndian)
        output.write(UInt32(fatSectors), endianess: .littleEndian)
        output.write(UInt32(directoryStart), endianess: .littleEndian)
        output.write(0 as UInt32, endianess: .littleEndian)
        output.write(UInt32(Layout.miniStreamCutoff), endianess: .littleEndian)
        output.write(miniFATSectors == 0 ? CompoundFileSector.ENDOFCHAIN : UInt32(miniFATStart), endianess: .littleEndian)
        output.write(UInt32(miniFATSectors), endianess: .littleEndian)
        output.write(difatSectors == 0 ? CompoundFileSector.ENDOFCHAIN : UInt32(difatStart), endianess: .littleEndian)
        output.write(UInt32(difatSectors), endianess: .littleEndian)

        var difat = [UInt32](repeating: CompoundFileSector.FREESECT, count: 109)
        for index in 0..<min(fatSectors, 109) {
            difat[index] = UInt32(fatStart + index)
        }
        output.write(difat, endianess: .littleEndian)
        output.writeZeros(toMultipleOf: headerSize)
    }

    private func writeEntry(_ node: Node, to output: inout OutputDataStream) {
        output.write(node.name, endianess: .littleEndian)
        output.write(repeating: 0, count: 64 - node.name.count * 2)
        output.write(UInt16((node.name.count + 1) * 2), endianess: .littleEndian)
        output.write(node.objectType.rawValue)
        output.write(node.color.rawValue)
        output.write(node.leftSibling, endianess: .littleEndian)
        output.write(node.rightSibling, endianess: .littleEndian)
        output.write(node.child, endianess: .littleEndian)
        node.clsid.write(to: &output)
        output.write(node.stateBits, endianess: .littleEndian)
        node.creationTime.write(to: &output)
        node.modifiedTime.write(to: &output)
        output.write(node.startSector, endianess: .littleEndian)
        output.write(node.size, endianess: .littleEndian)
    }

    /// Links `count` consecutive sectors from `start` into a chain.
    private static func chain(start: Int, count: Int, in table: inout [UInt32]) {
        guard count > 0 else {
            return
        }
        for sector in start..<(start + count - 1) {
            table[sector] = UInt32(sector + 1)
        }
        table[start + count - 1] = CompoundFileSector.ENDOFCHAIN
    }

    /// `date` as a FILETIME, or zero if it's nil.
    static func fileTime(_ date: Date?) -> FILETIME {
        return date.map(FILETIME.init) ?? FILETIME(rawValue: 0)
    }
}
