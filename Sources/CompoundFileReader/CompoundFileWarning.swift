//
//  CompoundFileWarning.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

/// A defect in a compound file.
///
/// Opening a file is deliberately lenient about its header and the chains that describe its structure
/// (DIFAT, directory, Mini FAT and mini stream), because real-world files are often slightly broken in ways that don't affect
/// their content. Opening records each such defect in `CompoundFile.warnings`. Stream contents are never
/// repaired: reading a stream whose chain is broken throws instead of returning wrong data.
///
/// `CompoundFile.validate()` checks the rest of the file, and reports the other cases. Opening a file
/// doesn't check them, so that readers that only need a few streams don't pay for a full check.
public enum CompoundFileWarning: Hashable, CustomStringConvertible, Sendable {
    /// A chain of sectors that describes the file's structure.
    public enum Chain: String, Hashable, Sendable {
        case difat = "DIFAT"
        case directory = "directory"
        case miniFAT = "Mini FAT"
        case miniStream = "mini stream"
    }

    /// The chain ended with `value` (for example FREESECT) after `sector`, instead of ENDOFCHAIN.
    /// The chain was read up to and including `sector`.
    case chainEndedUnexpectedly(chain: Chain, sector: UInt32, value: UInt32)

    /// The chain referred to `sector`, which is not in the file. The chain was read up to the sector before it.
    case chainSectorOutOfRange(chain: Chain, sector: UInt32)

    /// The chain visited `sector` a second time. The chain was read up to the sector before it.
    case chainCycle(chain: Chain, sector: UInt32)

    /// The header's `field` is `value`, which [MS-CFB] doesn't allow; `assumed`, the value it requires, was
    /// used instead. Opening reports the major version (worked out from the sector shift), the sector shift
    /// (from the major version), the mini sector shift and the mini stream cutoff size. `validate()` also
    /// reports a wrong byte order: the file is read as little-endian, as [MS-CFB] requires, whatever it says.
    case invalidHeaderField(field: String, value: UInt32, assumed: UInt32)

    /// FAT sector number `index` is at `location`, which is not in the file. Its FAT entries were treated as FREESECT.
    case fatSectorMissing(index: Int, location: UInt32)

    /// Entry `parentID` refers to `entryID` as a child or sibling, but there is no such entry. The reference was ignored.
    case entryOutOfRange(parentID: UInt32, entryID: UInt32)

    /// Entry `entryID` is referred to more than once in the directory tree (for example in a cycle).
    /// Only its first occurrence was used.
    case entryReferencedMultipleTimes(entryID: UInt32)

    /// Entry `entryID` is in the directory tree but is not valid. It was left out of its storage's children.
    case invalidEntry(entryID: UInt32, error: CompoundFileError)

    /// Two children of storage `storageID` are named `name`. `CompoundFileStorage.children` keeps the
    /// first; `orderedChildren` has both.
    case duplicateName(storageID: UInt32, name: String)

    /// Stream entry `entryID` has a child, which streams cannot have. The child was ignored.
    case streamHasChildren(entryID: UInt32)

    /// The children of storage `storageID` are not in the order [MS-CFB] requires: `entryID` comes after a
    /// sibling whose name sorts after its own. Lookups by name still find every child.
    case childrenNotSorted(storageID: UInt32, entryID: UInt32)

    /// Entry `entryID` is a valid storage or stream, but it is not in the directory tree, so readers won't
    /// see it. It may be left over from a deleted storage or stream.
    case unreachableEntry(entryID: UInt32)

    /// The stream (or, for the root entry, the mini stream) of entry `entryID` can't be read.
    case streamUnreadable(entryID: UInt32, error: CompoundFileError)

    /// `sector` is used by more than one chain. If `mini`, it is a mini sector.
    case sectorInMultipleChains(sector: UInt32, mini: Bool)

    /// FAT sector `sector` is marked `value` in the FAT instead of FATSECT.
    case fatSectorNotMarked(sector: UInt32, value: UInt32)

    /// DIFAT sector `sector` is marked `value` in the FAT instead of DIFSECT.
    case difatSectorNotMarked(sector: UInt32, value: UInt32)

    /// The header's `field` is `value`, but the file has `actual`. For the number of directory sectors in a
    /// version 3 file, `actual` is 0, the value [MS-CFB] requires.
    case headerCountMismatch(field: String, value: UInt32, actual: UInt32)

    /// The sector chain of entry `entryID` doesn't end after the stream's last sector: it continues with
    /// `next` instead of ENDOFCHAIN. `extraSectors` is the number of further sectors (or, if `mini`, mini
    /// sectors) in the chain, which may hold data left over from an earlier, larger version of the stream.
    /// For the root entry, this is the mini stream's chain.
    case chainLongerThanStream(entryID: UInt32, next: UInt32, extraSectors: Int, mini: Bool)

    /// Entry `entryID` is unallocated but not empty: it may be left over from a deleted storage or stream.
    /// `name` is the name it still holds, if any. Its other fields can be read with
    /// `CompoundFile.directoryEntry(_:)`.
    case unallocatedEntryNotEmpty(entryID: UInt32, name: String)

    public var description: String {
        func hex(_ value: UInt32) -> String { "0x" + String(value, radix: 16, uppercase: true) }
        switch self {
        case let .chainEndedUnexpectedly(chain, sector, value):
            return "The \(chain.rawValue) chain ends with \(hex(value)) after sector \(hex(sector)) instead of ENDOFCHAIN."
        case let .chainSectorOutOfRange(chain, sector):
            return "The \(chain.rawValue) chain refers to sector \(hex(sector)), which is not in the file."
        case let .chainCycle(chain, sector):
            return "The \(chain.rawValue) chain visits sector \(hex(sector)) twice."
        case let .invalidHeaderField(field, value, assumed):
            return "The header's \(field) is \(hex(value)); \(hex(assumed)) was used instead."
        case let .fatSectorMissing(index, location):
            return "FAT sector \(index) is at \(hex(location)), which is not in the file."
        case let .entryOutOfRange(parentID, entryID):
            return "Entry \(parentID) refers to entry \(hex(entryID)), which does not exist."
        case let .entryReferencedMultipleTimes(entryID):
            return "Entry \(entryID) is referred to more than once in the directory tree."
        case let .invalidEntry(entryID, error):
            return "Entry \(entryID) is not valid: \(error)."
        case let .duplicateName(storageID, name):
            return "Storage \(storageID) has more than one child named \"\(name)\"."
        case let .streamHasChildren(entryID):
            return "Stream entry \(entryID) has a child."
        case let .childrenNotSorted(storageID, entryID):
            return "The children of storage \(storageID) are not sorted: entry \(entryID) is out of order."
        case let .unreachableEntry(entryID):
            return "Entry \(entryID) is not in the directory tree."
        case let .streamUnreadable(entryID, error):
            return "The stream of entry \(entryID) can't be read: \(error)."
        case let .sectorInMultipleChains(sector, mini):
            return "\(mini ? "Mini sector" : "Sector") \(hex(sector)) is in more than one chain."
        case let .fatSectorNotMarked(sector, value):
            return "FAT sector \(hex(sector)) is marked \(hex(value)) in the FAT, not FATSECT."
        case let .difatSectorNotMarked(sector, value):
            return "DIFAT sector \(hex(sector)) is marked \(hex(value)) in the FAT, not DIFSECT."
        case let .headerCountMismatch(field, value, actual):
            return "The header's \(field) is \(value), but the file has \(actual)."
        case let .chainLongerThanStream(entryID, next, extraSectors, mini):
            if extraSectors > 0 {
                return "The chain of entry \(entryID) continues for \(extraSectors) \(mini ? "mini sector" : "sector")\(extraSectors == 1 ? "" : "s") after the stream ends."
            }
            return "The chain of entry \(entryID) ends with \(hex(next)) after the stream's last sector instead of ENDOFCHAIN."
        case let .unallocatedEntryNotEmpty(entryID, name):
            return name.isEmpty ? "Unallocated entry \(entryID) is not empty." : "Unallocated entry \(entryID) still holds the name \"\(name)\"."
        }
    }
}
