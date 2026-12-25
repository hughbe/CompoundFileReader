//
//  CompoundFileError.swift
//  
//
//  Created by Hugh Bellamy on 06/10/2020.
//

/// An error that stops a compound file from being opened, or a stream from being read.
public enum CompoundFileError: Error, Hashable, Sendable {
    /// The data does not start with the compound file signature.
    case invalidSignature(signature: UInt64)

    /// The major version is neither 3 nor 4, and the sector shift doesn't say which it should be.
    case invalidVersion(version: UInt16)

    /// A directory entry's name length is odd or more than 64 bytes.
    case invalidEntryNameLength(entryNameLength: UInt16)

    /// A directory entry's object type is not a storage, stream or root storage.
    case invalidEntryObjectType(objectType: UInt8)

    /// There is no directory entry with this ID.
    case invalidEntryID(entryID: UInt32)

    /// The data is too short to hold a compound file header.
    case fileTooSmall(size: Int)

    /// Directory entry 0 is missing or is not a root storage object.
    case invalidRootEntry

    /// A sector chain refers to a sector that is not in the file (or, for the mini stream, not in the mini stream).
    case sectorOutOfRange(sector: UInt32)

    /// A sector chain continues with a value that is not a regular sector or ENDOFCHAIN
    /// (for example FREESECT), after `sector`.
    case unexpectedSectorValue(sector: UInt32, value: UInt32)

    /// A sector chain visits `sector` twice.
    case cycleInChain(sector: UInt32)

    /// A stream's sector chain ends before the stream's size is reached.
    case chainTooShort(streamSize: UInt64, available: UInt64)

    /// A stream claims to be larger than the file (or mini stream) that holds it.
    case streamTooLarge(streamSize: UInt64)

    /// The storage with this ID is in the directory tree more than once, for example inside itself, so it can't be copied.
    case repeatedStorage(entryID: UInt32)

    /// The storage with this ID is more than 512 levels below the one being copied. Releasing a copy of storages nested much
    /// deeper than that can use up a thread's stack.
    case storagesTooDeep(entryID: UInt32)

    /// A requested byte range is not inside the stream.
    case invalidRange(offset: Int, count: Int, streamSize: UInt64)
}
