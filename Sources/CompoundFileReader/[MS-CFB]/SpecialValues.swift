//
//  SpecialValues.swift
//
//
//  Created by Hugh Bellamy on 06/10/2020.
//

/// [MS-CFB] 2.1 Compound File Sector Numbers and Types
/// Each sector, except for the header, is identified by a nonnegative, 32-bit sector number.
public enum CompoundFileSector {
    /// REGSECT 0x00000000 - 0xFFFFFFF9: Regular sector number.
    /// MAXREGSECT 0xFFFFFFFA: Maximum regular sector number.
    public static let MAXREGSECT: UInt32 = 0xFFFFFFFA

    /// Not applicable 0xFFFFFFFB: Reserved for future use.
    public static let reserved: UInt32 = 0xFFFFFFFB

    /// DIFSECT 0xFFFFFFFC: Specifies a DIFAT sector in the FAT.
    public static let DIFSECT: UInt32 = 0xFFFFFFFC

    /// FATSECT 0xFFFFFFFD: Specifies a FAT sector in the FAT.
    public static let FATSECT: UInt32 = 0xFFFFFFFD

    /// ENDOFCHAIN 0xFFFFFFFE: End of a linked chain of sectors.
    public static let ENDOFCHAIN: UInt32 = 0xFFFFFFFE

    /// FREESECT 0xFFFFFFFF: Specifies an unallocated sector in the FAT, Mini FAT, or DIFAT.
    public static let FREESECT: UInt32 = 0xFFFFFFFF
}

/// [MS-CFB] 2.6.1 Compound File Directory Entry: stream IDs.
public enum CompoundFileStreamID {
    /// MAXREGSID 0xFFFFFFFA: Maximum regular stream ID.
    public static let MAXREGSID: UInt32 = 0xFFFFFFFA

    /// NOSTREAM 0xFFFFFFFF: Terminator or empty pointer.
    public static let NOSTREAM: UInt32 = 0xFFFFFFFF
}
