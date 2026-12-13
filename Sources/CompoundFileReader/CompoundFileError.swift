//
//  CompoundFileError.swift
//  
//
//  Created by Hugh Bellamy on 06/10/2020.
//

/// An error that stops a compound file from being opened, or a stream from being read.
public enum CompoundFileError: Error, Equatable {
    case invalidSignature(signature: UInt64)
    case invalidVersion(version: UInt16)
    case invalidByteOrder(byteOrder: UInt16)
    case invalidSectorShift(sectorShift: UInt16)
    case invalidMiniSectorShift(miniSectorShift: UInt16)
    case invalidMiniStreamCutoffSize(miniStreamCutoffSize: UInt32)
    case invalidNumberOfDirectorySectors(numberOfDirectorySectors: UInt32)
    case invalidEntryNameLength(entryNameLength: UInt16)
    case invalidEntryObjectType(objectType: UInt8)
    case invalidEntryColorFlag(colorFlag: UInt8)
    case invalidEntryStartSectorLocation(startSectorLocation: UInt32)
    case invalidEntryStreamSize(streamSize: UInt64)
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

    /// A requested byte range is not inside the stream.
    case invalidRange(offset: Int, count: Int, streamSize: UInt64)
}
