//
//  CompoundFileStream.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import DataStream
import Foundation

/// A stream opened for reading at any offset.
///
/// `CompoundFileStorage.readData(offset:count:)` follows the stream's sector chain from its start on every
/// call, which is fine for reading a stream once but slow for many small reads into a large stream (as
/// DOC, XLS and PPT readers make). Opening a `CompoundFileStream` follows the chain once and remembers
/// where each run of consecutive sectors is in the file, so each read then costs only a binary search and
/// the copy. The chain is checked when the stream is opened, so reads only fail for ranges outside the stream.
///
/// A `CompoundFileStream` never changes, so it can be read from several threads at once.
public struct CompoundFileStream {
    /// A run of consecutive bytes in the file: `count` bytes of the stream from `offset`, at `fileOffset`.
    internal struct Run {
        let offset: Int
        let fileOffset: Int
        let count: Int
    }

    /// The storage this stream belongs to.
    public let storage: CompoundFileStorage

    /// The stream's size in bytes.
    public let count: Int

    private let runs: [Run]

    internal init(storage: CompoundFileStorage) throws {
        guard storage.objectType != .storageObject else {
            throw CompoundFileError.invalidRange(offset: 0, count: 0, streamSize: 0)
        }
        self.storage = storage
        self.runs = try storage.file.runs(entryID: storage.entryID)
        self.count = Int(storage.count)
    }

    /// The number of runs of consecutive sectors that hold the stream: 1 if the stream is not fragmented.
    public var fragmentCount: Int { runs.count }

    /// Reads the stream from `offset` into `buffer`, filling it. Throws if that is not inside the stream.
    public func read(into buffer: UnsafeMutableRawBufferPointer, offset: Int) throws {
        let count = buffer.count
        guard offset >= 0, offset <= self.count, count <= self.count - offset else {
            throw CompoundFileError.invalidRange(offset: offset, count: count, streamSize: UInt64(self.count))
        }
        guard count > 0 else {
            return
        }

        // The last run that starts at or before `offset`.
        var low = 0, high = runs.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if runs[middle].offset <= offset {
                low = middle
            } else {
                high = middle - 1
            }
        }

        storage.file.fileData.withUnsafeBytes { bytes in
            var index = low
            var position = offset
            var destination = 0
            while destination < count {
                let run = runs[index]
                let start = position - run.offset
                let length = min(run.count - start, count - destination)
                let fileOffset = run.fileOffset + start
                // Only the file's last sector can be partial: the bytes past the end are zeroes.
                let available = max(0, min(length, bytes.count - fileOffset))
                if available > 0 {
                    UnsafeMutableRawBufferPointer(rebasing: buffer[destination..<(destination + available)])
                        .copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[fileOffset..<(fileOffset + available)]))
                }
                if available < length {
                    UnsafeMutableRawBufferPointer(rebasing: buffer[(destination + available)..<(destination + length)])
                        .initializeMemory(as: UInt8.self, repeating: 0)
                }
                destination += length
                position += length
                index += 1
            }
        }
    }

    /// `count` bytes of the stream, from `offset`. Throws if that is not inside the stream.
    public func readData(offset: Int, count: Int) throws -> Data {
        guard count >= 0 else {
            throw CompoundFileError.invalidRange(offset: offset, count: count, streamSize: UInt64(self.count))
        }
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { try read(into: $0, offset: offset) }
        return result
    }

    /// The whole stream. This can't fail: the chain was checked when the stream was opened.
    public func readData() -> Data {
        return try! readData(offset: 0, count: count)
    }
}

#if compiler(>=5.5)
extension CompoundFileStream: @unchecked Sendable {}
#endif

extension CompoundFileStorage {
    /// Opens the stream for reading at any offset, checking its sector chain once. For the root storage, opens
    /// the mini stream. Throws if the chain is broken, and `invalidRange` for other storages. See
    /// `CompoundFileStream`.
    public func openStream() throws -> CompoundFileStream {
        return try CompoundFileStream(storage: self)
    }
}

extension CompoundFile {
    /// The runs of consecutive bytes in the file that hold the stream with entry `entryID`, in order.
    internal func runs(entryID: UInt32) throws -> [CompoundFileStream.Run] {
        let size = withDirectory { $0.streamSize(entryID) }
        guard size <= UInt64(Int.max) else {
            throw CompoundFileError.streamTooLarge(streamSize: size)
        }
        try checkRead(entryID: entryID, offset: 0, count: Int(size))
        guard size > 0 else {
            return []
        }

        return try withChains { chains in
            let mini = chains.directory.usesMiniStream(entryID, cutoff: miniStreamCutoffSize)
            let unit = mini ? miniSectorSize : sectorSize
            let total = Int(size)
            let units = (total + unit - 1) / unit
            var runs = [CompoundFileStream.Run]()
            var runOffset = 0, runFileOffset = -1, runCount = 0
            try chains.walk(start: chains.directory.startSector(entryID), mini: mini, units: units, streamSize: size) { index, sector in
                let fileOffset = mini ? chains.miniSectorOffset(sector) : chains.file.sectorOffset(sector)
                let length = min(unit, total - index * unit)
                if fileOffset == runFileOffset + runCount {
                    runCount += length
                } else {
                    if runCount > 0 {
                        runs.append(CompoundFileStream.Run(offset: runOffset, fileOffset: runFileOffset, count: runCount))
                    }
                    runOffset = index * unit
                    runFileOffset = fileOffset
                    runCount = length
                }
            }
            runs.append(CompoundFileStream.Run(offset: runOffset, fileOffset: runFileOffset, count: runCount))
            return runs
        }
    }
}
