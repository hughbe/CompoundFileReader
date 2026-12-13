//
//  CompoundFileStorage.swift
//
//
//  Created by Hugh Bellamy on 06/10/2020.
//

import DataStream
import Foundation
import WindowsDataTypes

/// A storage (a folder), a stream (a file) or the root storage in a compound file.
///
/// A `CompoundFileStorage` is a lightweight reference to a directory entry in `file`, which it keeps alive.
/// Its properties are read from the file's bytes when asked for.
public struct CompoundFileStorage: CustomStringConvertible {
    /// The compound file this belongs to.
    public let file: CompoundFile

    /// The ID of this storage's directory entry.
    public let entryID: UInt32

    internal init(file: CompoundFile, entryID: UInt32) {
        self.file = file
        self.entryID = entryID
    }

    /// The raw directory entry, with every field as stored in the file.
    public var entry: CompoundFileDirectoryEntry {
        return file.withDirectory { $0.entry(entryID)! }
    }

    /// The entry's name. "Root Entry" for the root storage of a file written to the specification.
    public var name: String {
        return file.withDirectory { $0.name(entryID) }
    }

    /// The stream's size in bytes. For the root storage, the size of the mini stream. For other storages,
    /// the size as stored, which is 0 unless the file is damaged.
    public var count: UInt64 {
        return file.withDirectory { $0.streamSize(entryID) }
    }

    /// Whether this is a stream, a storage or the root storage. An entry whose stored type is not valid
    /// reads as `unknownOrUnallocated`; `entry.rawObjectType` has the stored value.
    public var objectType: CompoundFileObjectType {
        return CompoundFileObjectType(rawValue: file.withDirectory { $0.objectType(entryID) }) ?? .unknownOrUnallocated
    }

    /// Whether this is a stream.
    public var isStream: Bool { objectType == .streamObject }

    /// Whether this is a storage, including the root storage.
    public var isStorage: Bool { objectType == .storageObject || objectType == .rootStorageObject }

    /// Whether this is the root storage.
    public var isRoot: Bool { objectType == .rootStorageObject }

    /// The object class GUID of a storage, as stored: all zeroes if none is set. Streams should have all zeroes.
    public var clsid: GUID { entry.clsid }

    /// User-defined flags of a storage.
    public var stateBits: UInt32 { entry.stateBits }

    /// When the storage was created, or nil if not recorded.
    public var creationTime: Date? {
        let time = entry.creationTime
        return time.rawValue == 0 ? nil : time.date
    }

    /// When the storage was last modified, or nil if not recorded.
    public var modifiedTime: Date? {
        let time = entry.modifiedTime
        return time.rawValue == 0 ? nil : time.date
    }

    // MARK: - Children

    /// The child named `name`: matched exactly, or failing that ignoring case, as [MS-CFB] compares names.
    /// This is the fastest way to find a child.
    public subscript(name: String) -> CompoundFileStorage? {
        return file.child(of: entryID, named: name).map { CompoundFileStorage(file: file, entryID: $0) }
    }

    /// The storage or stream at `path`: names separated by "/", relative to this storage.
    public func storage(atPath path: String) -> CompoundFileStorage? {
        var current = self
        for component in path.split(separator: "/") {
            guard let next = current[String(component)] else {
                return nil
            }
            current = next
        }
        return current
    }

    /// The storage's children, in the order of the directory tree: in a valid file, by name length, then by
    /// uppercase name. Includes every child, even if two have the same name.
    public var orderedChildren: [CompoundFileStorage] {
        return file.childIndex(of: entryID).ids.map { CompoundFileStorage(file: file, entryID: $0) }
    }

    /// The storage's children, by name. If two children have the same name, this has the one that comes
    /// first in `orderedChildren`. To find one child, `subscript(_:)` is faster.
    public var children: [String: CompoundFileStorage] {
        return file.childIndex(of: entryID).byName.mapValues { CompoundFileStorage(file: file, entryID: $0) }
    }

    // MARK: - Data

    /// Whether the stream's data is in the mini stream rather than in regular sectors.
    public var usesMiniStream: Bool {
        return file.withDirectory { $0.usesMiniStream(entryID, cutoff: file.miniStreamCutoffSize) }
    }

    /// The sectors (or mini sectors, if `usesMiniStream`) that hold the stream's data, in order, up to
    /// ENDOFCHAIN. Throws if the chain is broken. Empty for storages other than the root, and for empty streams.
    public func sectorChain() throws -> [UInt32] {
        guard objectType != .storageObject, count > 0 else {
            return []
        }
        return try file.sectorChain(start: entry.startSectorLocation, mini: usesMiniStream)
    }

    /// The whole stream. For the root storage, the mini stream. Empty for other storages.
    /// Throws if the stream's sector chain is broken.
    public func readData() throws -> Data {
        guard objectType != .storageObject else {
            return Data()
        }
        let count = self.count
        guard count <= UInt64(Int.max) else {
            throw CompoundFileError.streamTooLarge(streamSize: count)
        }
        return try readData(offset: 0, count: Int(count))
    }

    /// `count` bytes of the stream, from `offset`. For the root storage, from the mini stream. Throws if the
    /// range is not inside the stream (always, for other storages), or if the stream's sector chain is broken.
    public func readData(offset: Int, count: Int) throws -> Data {
        guard objectType != .storageObject else {
            throw CompoundFileError.invalidRange(offset: offset, count: count, streamSize: 0)
        }
        // Check the range, and that the file could hold it, before allocating: a bogus size in a damaged
        // file must not exhaust memory.
        try file.checkRead(entryID: entryID, offset: offset, count: count)
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { buffer in
            try file.read(entryID: entryID, offset: offset, count: count, into: buffer)
        }
        return result
    }

    /// Reads the stream from `offset` into `buffer`, filling it, without allocating. Throws if that is not
    /// inside the stream (always, for storages other than the root), or if the stream's sector chain is broken.
    public func read(into buffer: UnsafeMutableRawBufferPointer, offset: Int = 0) throws {
        guard objectType != .storageObject else {
            throw CompoundFileError.invalidRange(offset: offset, count: buffer.count, streamSize: 0)
        }
        try file.read(entryID: entryID, offset: offset, count: buffer.count, into: buffer)
    }

    /// The whole stream as a `DataStream`. Throws if the stream's sector chain is broken.
    public func readDataStream() throws -> DataStream {
        return DataStream(try readData())
    }

    /// The whole stream, or empty data if it can't be read. Prefer `readData()`, which says why.
    public var data: Data { (try? readData()) ?? Data() }

    /// The whole stream as a `DataStream`, or an empty one if it can't be read. Prefer `readDataStream()`.
    public var dataStream: DataStream { DataStream(data) }

    /// This storage and everything under it, one entry per line, with each stream's size.
    public var description: String {
        var visited = Set<UInt32>()
        return getDescription(level: 0, visited: &visited)
    }

    private func getDescription(level: Int, visited: inout Set<UInt32>) -> String {
        var s = "\(String(repeating: "\t", count: level))- \(name) (\(count) bytes)"
        // Storages outside the directory tree can refer back to each other: list each only once.
        guard visited.insert(entryID).inserted else {
            return s
        }
        for child in orderedChildren {
            s += "\n"
            s += child.getDescription(level: level + 1, visited: &visited)
        }
        return s
    }
}

#if compiler(>=5.5)
extension CompoundFileStorage: @unchecked Sendable {}
#endif

extension CompoundFile {
    /// Reads the start of `storage`'s stream into `buffer`, filling it. Throws if `buffer` is larger than the
    /// stream. Prefer `storage.read(into:offset:)`.
    public func readFile(storage: CompoundFileStorage, buffer: UnsafeMutableBufferPointer<UInt8>) throws {
        try storage.read(into: UnsafeMutableRawBufferPointer(buffer))
    }
}
