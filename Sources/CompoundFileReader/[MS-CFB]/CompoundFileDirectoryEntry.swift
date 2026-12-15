//
// CompoundFileDirectoryEntry.swift
//
//
// Created by Hugh Bellamy on 06/10/2020.
//

import DataStream
import WindowsDataTypes

/// [MS-CFB] 2.6 Compound File Directory Sectors
/// The directory entry array is a structure that is used to contain information about the stream and storage objects in a
/// compound file, and to maintain a tree-style containment structure. The directory entry array is allocated as a standard
/// chain of directory sectors within the FAT. Each directory entry is identified by a nonnegative number that is called the
/// stream ID. The first sector of the directory sector chain MUST contain the root storage directory entry as the first
/// directory entry at stream ID 0.
/// [MS-CFB] 2.6.1 Compound File Directory Entry
/// The directory entry array is an array of directory entries that are grouped into a directory sector.
/// Each storage object or stream object within a compound file is represented by a single directory entry. The space for the
/// directory sectors that are holding the array is allocated from the FAT. The valid values for a stream ID, which are used in
/// the Child ID, Right Sibling ID, and Left Sibling ID fields, are 0 through MAXREGSID (0xFFFFFFFA). The special value
/// NOSTREAM (0xFFFFFFFF) is used as a terminator.
/// Stream ID name Integer value Description
/// REGSID 0x00000000 through 0xFFFFFFF9 Regular stream ID to identify the directory entry.
/// MAXREGSID 0xFFFFFFFA Maximum regular stream ID.
/// NOSTREAM 0xFFFFFFFF Terminator or empty pointer.
/// The directory entry size is fixed at 128 bytes. The name in the directory entry is limited to 32 Unicode UTF-16 code
/// points, including the required Unicode terminating null character. Directory entries are grouped into blocks to form
/// directory sectors. There are four directory entries in a 512-byte directory sector (version 3 compound file), and there
/// are 32 directory entries in a 4,096-byte directory sector (version 4 compound file). The number of directory entries
/// can exceed the number of storage objects and stream objects due to unallocated directory entries.
/// The detailed Directory Entry structure is specified below.
public struct CompoundFileDirectoryEntry: CustomDebugStringConvertible, Sendable {
    /// The size of a directory entry in bytes.
    public static let size: UInt32 = 128

    /// The entry's stream ID: its index in the directory.
    public let id: UInt32

    /// Directory Entry Name (64 bytes): This field MUST contain a Unicode string for the storage or
    /// stream name encoded in UTF-16. The name MUST be terminated with a UTF-16 terminating null
    /// character. Thus, storage and stream names are limited to 32 UTF-16 code points, including the
    /// terminating null character. When locating an object in the compound file except for the root
    /// storage, the directory entry name is compared by using a special case-insensitive uppercase
    /// mapping, described in Red-Black Tree. The following characters are illegal and MUST NOT be part
    /// of the name: '/', '\', ':', '!'.
    public let rawName: [UInt16]

    /// Directory Entry Name Length (2 bytes): This field MUST match the length of the Directory Entry Name
    /// Unicode string in bytes. The length MUST be a multiple of 2 and include the terminating null character
    /// in the count. This length MUST NOT exceed 64, the maximum size of the Directory Entry Name field.
    public let nameLength: UInt16

    /// The name, from `rawName` and `nameLength`. If `nameLength` is not valid, the name up to the first
    /// null character.
    public let name: String

    /// Object Type (1 byte): This field MUST be 0x00, 0x01, 0x02, or 0x05, depending on the actual type
    /// of object. All other values are not valid
    public let rawObjectType: UInt8

    /// Color Flag (1 byte): This field MUST be 0x00 (red) or 0x01 (black). All other values are not valid.
    public let rawColorFlag: UInt8

    /// Left Sibling ID (4 bytes): This field contains the stream ID of the left sibling. If there is no left
    /// sibling, the field MUST be set to NOSTREAM (0xFFFFFFFF).
    /// Value Meaning
    /// REGSID 0x00000000 — 0xFFFFFFF9 Regular stream ID to identify the directory entry.
    /// MAXREGSID 0xFFFFFFFA Maximum regular stream ID.
    /// NOSTREAM 0xFFFFFFFF If there is no left sibling.
    public let leftSiblingID: UInt32

    /// Right Sibling ID (4 bytes): This field contains the stream ID of the right sibling. If there is no right
    /// sibling, the field MUST be set to NOSTREAM (0xFFFFFFFF).Value Meaning
    /// REGSID 0x00000000 — 0xFFFFFFF9 Regular stream ID to identify the directory entry.
    /// MAXREGSID 0xFFFFFFFA Maximum regular stream ID.
    /// NOSTREAM 0xFFFFFFFF If there is no right sibling.
    public let rightSiblingID: UInt32

    /// Child ID (4 bytes): This field contains the stream ID of a child object. If there is no child object,
    /// including all entries for stream object the field MUST be set to NOSTREAM (0xFFFFFFFF)
    /// REGSID 0x00000000 — 0xFFFFFFF9 Regular stream ID to identify the directory entry.
    /// MAXREGSID 0xFFFFFFFA Maximum regular stream ID.
    /// NOSTREAM 0xFFFFFFFF If there is no child object.
    public let childID: UInt32

    /// CLSID (16 bytes): This field contains an object class GUID, if this entry is for a storage object or
    /// root storage object. For a stream object, this field MUST be set to all zeroes. A value containing all
    /// zeroes in a storage or root storage directory entry is valid, and indicates that no object class is
    /// associated with the storage. If an implementation of the file format enables applications to create
    /// storage objects without explicitly setting an object class GUID, it MUST write all zeroes by default.
    /// If this value is not all zeroes, the object class GUID can be used as a parameter to start
    /// applications.
    /// Value                              | Meaning
    /// ------------------------------------------------------------------------------------
    /// 0x00000000000000000000000000000000 | No object class is associated with the storage.
    public let clsid: GUID

    /// State Bits (4 bytes): This field contains the user-defined flags if this entry is for a storage object or
    /// root storage object. For a stream object, this field SHOULD be set to all zeroes because many
    /// implementations provide no way for applications to retrieve state bits from a stream object. If an
    /// implementation of the file format enables applications to create storage objects without explicitly
    /// setting state bits, it MUST write all zeroes by default.
    /// Value      | Meaning
    /// -------------------------------------------------------------------------------
    /// 0x00000000 | Default value when no state bits are explicitly set on the object.
    public let stateBits: UInt32

    /// Creation Time (8 bytes): This field contains the creation time for a storage object, or all zeroes to
    /// indicate that the creation time of the storage object was not recorded. The Windows FILETIME
    /// structure is used to represent this field in UTC. For a stream object, this field MUST be all zeroes.
    /// For a root storage object, this field MUST be all zeroes and the creation time is retrieved or set on
    /// the compound file itself.
    /// Value              | Meaning
    /// ------------------------------------------------------------------
    /// 0x0000000000000000 | No creation time was recorded for the object.
    public let creationTime: FILETIME

    /// Modified Time (8 bytes): This field contains the modification time for a storage object, or all
    /// zeroes to indicate that the modified time of the storage object was not recorded. The Windows
    /// FILETIME structure is used to represent this field in UTC. For a stream object, this field MUST be
    /// all zeroes. For a root storage object, this field MAY be set to all zeroes and the modified time
    /// is retrieved or set on the compound file itself
    /// Value              | Meaning
    /// -------------------|----------------------------------------------
    /// 0x0000000000000000 | No modified time was recorded for the object.
    public let modifiedTime: FILETIME

    /// Starting Sector Location (4 bytes): This field contains the first sector location if this is a stream
    /// object. For a root storage object, this field MUST contain the first sector of the mini stream, if the
    /// mini stream exists. For a storage object, this field MUST be set to all zeroes.
    public let startSectorLocation: UInt32

    /// Stream Size (8 bytes): This 64-bit integer field contains the size of the user-defined data if this is a stream object. For a root storage
    /// object, this field contains the size of the mini stream. For a storage object, this field MUST be set to all zeroes.
    ///  For a version 3 compound file 512-byte sector size, the value of this field MUST be less than or equal to 0x80000000. (Equivalently,
    /// this requirement can be stated: the size of a stream or of the mini stream in a version 3 compound file MUST be less than or equal to
    /// 2 gigabytes (GB).) Note that as a consequence of this requirement, the most significant 32 bits of this field MUST be zero in a version 3
    /// compound file. However, implementers should be aware that some older implementations did not initialize the most significant 32 bits of
    /// this field, and these bits might therefore be nonzero in files that are otherwise valid version 3 compound files. Although this document does
    /// not normatively specify parser behavior, it is recommended that parsers ignore the most significant 32 bits of this field in version 3 compound
    /// files, treating it as if its value were zero, unless there is a specific reason to do otherwise (for example, a parser whose purpose is to verify
    /// the correctness of a compound file).
    public let rawStreamSize: UInt64

    /// `rawStreamSize`, with the most significant 32 bits ignored in a version 3 compound file, as the
    /// specification recommends.
    public let streamSize: UInt64

    /// Parses entry `id` from the 128 bytes at `bytes`. Never fails: use `validationError` to check it.
    internal init(id: UInt32, bytes: UnsafeRawBufferPointer, majorVersion: UInt16) {
        precondition(bytes.count >= 128)
        func u16(_ o: Int) -> UInt16 { UInt16(bytes[o]) | UInt16(bytes[o + 1]) << 8 }
        func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) | UInt32(u16(o + 2)) << 16 }
        func u64(_ o: Int) -> UInt64 { UInt64(u32(o)) | UInt64(u32(o + 4)) << 32 }

        self.id = id
        var rawName = [UInt16]()
        rawName.reserveCapacity(32)
        for i in 0..<32 {
            rawName.append(u16(i * 2))
        }
        self.rawName = rawName
        self.nameLength = u16(64)
        if nameLength == 0 {
            self.name = ""
        } else if nameLength % 2 == 0 && nameLength <= 64 {
            self.name = String(decoding: rawName[0..<(Int(nameLength) / 2 - 1)], as: UTF16.self)
        } else {
            self.name = String(decoding: rawName.prefix { $0 != 0 }, as: UTF16.self)
        }

        self.rawObjectType = bytes[66]
        self.rawColorFlag = bytes[67]
        self.leftSiblingID = u32(68)
        self.rightSiblingID = u32(72)
        self.childID = u32(76)
        self.clsid = GUID(u32(80), u16(84), u16(86), (0..<8).map { bytes[88 + $0] })
        self.stateBits = u32(96)
        self.creationTime = FILETIME(dwLowDateTime: u32(100), dwHighDateTime: u32(104))
        self.modifiedTime = FILETIME(dwLowDateTime: u32(108), dwHighDateTime: u32(112))
        self.startSectorLocation = u32(116)
        self.rawStreamSize = u64(120)
        self.streamSize = majorVersion == 0x0003 ? rawStreamSize & 0xFFFFFFFF : rawStreamSize
    }

    /// The object type, or `nil` if `rawObjectType` is not a valid value.
    public var objectType: CompoundFileObjectType? { CompoundFileObjectType(rawValue: rawObjectType) }

    /// The color flag, or `nil` if `rawColorFlag` is not a valid value.
    public var colorFlag: ColorFlag? { ColorFlag(rawValue: rawColorFlag) }

    /// Why this entry cannot be used as a storage or stream, or `nil` if it can. An invalid color flag
    /// is not counted: colors only balance the tree and do not affect reading.
    public var validationError: CompoundFileError? {
        guard let objectType = objectType, objectType != .unknownOrUnallocated else {
            return .invalidEntryObjectType(objectType: rawObjectType)
        }
        if nameLength % 2 != 0 || nameLength > 64 {
            return .invalidEntryNameLength(entryNameLength: nameLength)
        }
        return nil
    }

    /// Every field, one per line.
    public var debugDescription: String {
        var s = ""
        s += "-- CompoundFileEntry \(id) --\n"
        s += "- Name: \(name)\n"
        s += "- Name Length: \(nameLength)\n"
        s += "- Object Type: \(objectType.map { "\($0)" } ?? rawObjectType.hexString)\n"
        s += "- Color Flag: \(colorFlag.map { "\($0)" } ?? rawColorFlag.hexString)\n"
        s += "- Left Sibling ID: \(leftSiblingID.hexString)\n"
        s += "- Right Sibling ID: \(rightSiblingID.hexString)\n"
        s += "- Child ID: \(childID.hexString)\n"
        s += "- CLSID: \(clsid)\n"
        s += "- State Bits: \(stateBits.hexString)\n"
        s += "- Creation Time: \(creationTime)\n"
        s += "- Modified Time: \(modifiedTime)\n"
        s += "- Starting Sector Location: \(startSectorLocation.hexString)\n"
        s += "- Stream Size: \(rawStreamSize.hexString)\n"
        return s
    }
}
