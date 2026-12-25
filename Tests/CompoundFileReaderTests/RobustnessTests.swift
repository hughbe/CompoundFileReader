//
//  RobustnessTests.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

import CompoundFileReader
#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import XCTest

/// Damaged and edge-case files. The files in Resources/crafted are made by Tests/make_crafted_files.py:
/// each damaged file is `edge_v3.cfb` with one defect.
final class RobustnessTests: XCTestCase {
    /// SHA-256 of each stream in edge_v3.cfb and edge_v4.cfb, by path.
    static let edgeStreams: [String: String] = [
        "A": "2b0f005446825d810e329674d32a7f861f3fe1000608f6dfa24ddf8eeb534fe0",
        "B": "5b58904586cb301d2ab2265713db8885734fb7b89fbf0b06b904d31822de5025",
        "C": "028d128e1e0c3e468916d77de0b297bb8d05d88b56532c8d2dcb0a1f1175b604",
        "D": "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        "S/E": "ca5d132154beaea21518250d27eb0c61597dbdc11671e032e89aa85f03be48ff",
        "S/F": "2e76a7f45caa001a7993efefd1a50129c51cade558cdb25ab1ec5eebc3d81c3c",
        "S/T/G": "3e23e8160039594a33894f6564e1b1348bbd7a0088d42c4acb73eeaed59c009d",
    ]

    func testEdgeFiles() throws {
        for name in ["edge_v3", "edge_v4"] {
            let file = try crafted(name)
            XCTAssertEqual([], file.warnings, name)
            XCTAssertEqual([], file.validate(), name)
            try assertStreams(file, readable: Array(RobustnessTests.edgeStreams.keys))

            let root = file.rootStorage
            XCTAssertTrue(root.isRoot)
            XCTAssertEqual(["A", "B", "C", "D", "S"], root.orderedChildren.map { $0.name })
            XCTAssertEqual(["E", "F", "T"], root["S"]!.orderedChildren.map { $0.name })
            XCTAssertTrue(root["S"]!.isStorage)
            XCTAssertEqual(Data(), try root["S"]!.readData())
            // Streams smaller than the cutoff (4096 bytes) are in the mini stream.
            XCTAssertTrue(root["B"]!.usesMiniStream)
            XCTAssertFalse(root["C"]!.usesMiniStream)
            XCTAssertEqual(0, root["D"]!.count)
            XCTAssertEqual([], try root["D"]!.sectorChain())
        }
    }

    func testRootSmallerThanCutoff() throws {
        // The mini stream is always in regular sectors, even when it is smaller than the cutoff.
        let file = try crafted("small_root")
        XCTAssertEqual(128, file.rootStorage.count)
        XCTAssertEqual(128, try file.rootStorage.readData().count)
        XCTAssertEqual("a36b0d591949e2dddead8d411d895095623b22c8ef59d9c3386348811c98e967", sha256(try file.rootStorage["x"]!.readData()))
    }

    func testRootStorageData() throws {
        // The root's data (the mini stream) starts at sector 0x57 here.
        let file = try CompoundFile(data: try getData(name: "VBA Project", fileExtension: "pps"))
        XCTAssertEqual("79f5608c33f9840717c380326385656a6c0353a8cc7b776c9ddf7c1dc8ac4f6a", sha256(try file.rootStorage.readData()))
    }

    /// Damaged files that open: the damage is confined to some streams or entries, and reading anything
    /// damaged throws, while everything else reads correctly.
    func testDamagedCraftedFiles() throws {
        let allStreams = Set(RobustnessTests.edgeStreams.keys)
        let cases: [(name: String, unreadable: [String: CompoundFileError], missing: Set<String>, validation: [CompoundFileWarning])] = [
            ("cyc_sibling", [:], [], [.entryReferencedMultipleTimes(entryID: 1)]),
            ("cyc_child", [:], ["S/E", "S/F", "S/T/G"],
             [.entryReferencedMultipleTimes(entryID: 0)] + (6...9).map { .unreachableEntry(entryID: $0) }),
            ("short_chain", ["C": .streamTooLarge(streamSize: 1 << 20)], [],
             [.streamUnreadable(entryID: 3, error: .streamTooLarge(streamSize: 1 << 20))]),
            ("bad_start", ["C": .sectorOutOfRange(sector: 0x00FFFFFF)], [],
             [.streamUnreadable(entryID: 3, error: .sectorOutOfRange(sector: 0x00FFFFFF))]),
            ("bad_mini_start", ["A": .sectorOutOfRange(sector: 0x0FFFFFFF)], [],
             [.streamUnreadable(entryID: 1, error: .sectorOutOfRange(sector: 0x0FFFFFFF))]),
            ("fat_cycle", ["C": .cycleInChain(sector: 0)], [],
             [.streamUnreadable(entryID: 3, error: .cycleInChain(sector: 0))]),
            ("child_oob", [:], allStreams,
             [.entryOutOfRange(parentID: 0, entryID: 0x00100000)] + (1...9).map { .unreachableEntry(entryID: $0) }),
            ("huge_size_v4", ["C": .streamTooLarge(streamSize: 1 << 62)], [],
             [.streamUnreadable(entryID: 3, error: .streamTooLarge(streamSize: 1 << 62))]),
            ("minifat_free", ["B": .unexpectedSectorValue(sector: 1, value: CompoundFileSector.FREESECT)], [],
             [.streamUnreadable(entryID: 2, error: .unexpectedSectorValue(sector: 1, value: CompoundFileSector.FREESECT))]),
            ("bad_name_len", [:], ["A"], [.invalidEntry(entryID: 1, error: .invalidEntryNameLength(entryNameLength: 66))]),
        ]
        for (name, unreadable, missing, validation) in cases {
            let file = try crafted(name)
            XCTAssertEqual([], file.warnings, name)
            XCTAssertEqual(validation, file.validate(), name)
            try assertStreams(file, readable: Array(allStreams.subtracting(missing).subtracting(unreadable.keys)),
                              unreadable: unreadable, missing: missing, context: name)
        }
    }

    func testDamagedDirectoryChain() throws {
        // The directory chain loops back to its first sector: only that sector's 4 entries are read.
        let file = try crafted("dir_chain_cycle")
        XCTAssertEqual([.chainCycle(chain: .directory, sector: 4)], file.warnings)
        XCTAssertEqual(4, file.directoryEntryCount)
        XCTAssertEqual(file.warnings + [.entryOutOfRange(parentID: 0, entryID: 0xB)] + (1...3).map { .unreachableEntry(entryID: $0) },
                       file.validate())
        XCTAssertEqual([], file.rootStorage.orderedChildren.map { $0.name })
    }

    func testUnreadableFiles() throws {
        XCTAssertThrowsError(try crafted("root_type")) { XCTAssertEqual(.invalidRootEntry, $0 as? CompoundFileError) }
        XCTAssertThrowsError(try crafted("truncated")) { XCTAssertEqual(.invalidRootEntry, $0 as? CompoundFileError) }
        XCTAssertThrowsError(try CompoundFile(data: Data(count: 100))) { XCTAssertEqual(.fileTooSmall(size: 100), $0 as? CompoundFileError) }
        for (name, fileExtension) in [("CorruptedDoc_bug36", "doc"), ("empty_directory_chain", "doc")] {
            XCTAssertThrowsError(try CompoundFile(data: try getData(name: name, fileExtension: fileExtension))) {
                XCTAssertEqual(.invalidRootEntry, $0 as? CompoundFileError)
            }
        }
    }

    func testDamagedHeaders() throws {
        // Header fields that [MS-CFB] fixes for each version are worked out when they are damaged.
        let wordDocument = "1dd0999f3761e5fbeac702710c9a3a558d7252445b0f5056075069b1f56fdb03"
        let cases: [(name: String, fileExtension: String, warnings: [CompoundFileWarning])] = [
            ("corrupted-sector-chain", "cfs", [.invalidHeaderField(field: "sector shift", value: 5, assumed: 9),
                                               .invalidHeaderField(field: "mini sector shift", value: 2, assumed: 6)]),
            ("corrupted-sector-chain-2", "doc", [.invalidHeaderField(field: "sector shift", value: 1, assumed: 9)]),
            ("no_sectors", "doc", [.invalidHeaderField(field: "sector shift", value: 25, assumed: 9)]),
        ]
        for (name, fileExtension, warnings) in cases {
            let file = try CompoundFile(data: try getData(name: name, fileExtension: fileExtension))
            XCTAssertEqual(warnings, file.warnings, name)
            XCTAssertEqual(512, file.sectorSize, name)
            XCTAssertEqual(6, file.rootStorage.orderedChildren.count, name)
            XCTAssertEqual(wordDocument, sha256(try file.rootStorage["WordDocument"]!.readData()), name)
        }

        // Unknown versions, mini stream cutoffs and byte orders, in an otherwise valid file.
        var data = try getData(name: "edge_v3", fileExtension: "cfb")
        data[26] = 7 // major version
        data[28] = 0 // byte order
        data[56] = 0 // mini stream cutoff size: 0x1000 -> 0
        data[57] = 0
        let file = try CompoundFile(data: data)
        XCTAssertEqual(3, file.majorVersion)
        XCTAssertEqual(4096, file.miniStreamCutoffSize)
        XCTAssertEqual([.invalidHeaderField(field: "major version", value: 7, assumed: 3),
                        .invalidHeaderField(field: "mini stream cutoff size", value: 0, assumed: 4096)], file.warnings)
        XCTAssertEqual(file.warnings + [.invalidHeaderField(field: "byte order", value: 0xFF00, assumed: 0xFFFE)], file.validate())
        try assertStreams(file, readable: Array(RobustnessTests.edgeStreams.keys))

        // A version that can't be worked out.
        data[30] = 7 // sector shift
        XCTAssertThrowsError(try CompoundFile(data: data)) { XCTAssertEqual(.invalidVersion(version: 7), $0 as? CompoundFileError) }
        // Not a compound file at all.
        data[0] = 0
        XCTAssertThrowsError(try CompoundFile(data: data)) {
            guard case .invalidSignature? = $0 as? CompoundFileError else { return XCTFail("\($0)") }
        }
    }

    func testForensicChecks() throws {
        // validate() reports what's left over from earlier versions of a file, even though it can be read.
        var data = try getData(name: "edge_v3", fileExtension: "cfb")
        func set(_ offset: Int, _ bytes: [UInt8]) { data.replaceSubrange(offset..<(offset + bytes.count), with: bytes) }
        set(64, [9, 0, 0, 0])            // header: number of mini FAT sectors (the file has 1)
        set(15616 + 120, [0, 0x10])       // entry 6, "S/E": 5000 bytes -> 4096, leaving 2 sectors of slack
        set(16128, [0x58, 0])             // unallocated entry 10: the name "X"
        set(16128 + 64, [4, 0])
        let file = try CompoundFile(data: data)
        XCTAssertEqual([], file.warnings)
        let warnings = file.validate()
        XCTAssertEqual(3, warnings.count, "\(warnings)")
        XCTAssertEqual(.headerCountMismatch(field: "number of mini FAT sectors", value: 9, actual: 1), warnings.first)
        XCTAssert(warnings.contains(.unallocatedEntryNotEmpty(entryID: 10, name: "X")), "\(warnings)")
        XCTAssert(warnings.contains { if case .chainLongerThanStream(6, _, 2, false) = $0 { return true } else { return false } }, "\(warnings)")
        XCTAssertEqual(4096, try file.storage(atPath: "S/E")!.readData().count)

        // The mini stream's chain, which is the root entry's: 4288 bytes -> 512, leaving 8 sectors of slack.
        set(14848 + 120, [0, 2])
        XCTAssert(try CompoundFile(data: data).validate().contains {
            if case .chainLongerThanStream(0, _, 8, false) = $0 { return true } else { return false }
        })
    }

    func testCyclicFAT() throws {
        // Used to hang. The directory chain is a sector that refers to itself.
        let file = try CompoundFile(data: try getData(name: "CyclicFAT", fileExtension: "cfs"))
        XCTAssertEqual([.chainCycle(chain: .directory, sector: 1)], file.warnings)
        XCTAssertEqual(file.warnings + [.headerCountMismatch(field: "number of mini FAT sectors", value: 1, actual: 3),
                                        .entryOutOfRange(parentID: 2, entryID: 5), .entryOutOfRange(parentID: 2, entryID: 6)], file.validate())
        let stream = file.storage(atPath: "MyStorage/MyStream")!
        XCTAssertEqual("6caf38d537984e261527b8caef5f990fb91415a1db917198821a79ed28997973", sha256(try stream.readData()))
        XCTAssertNotNil(file.storage(atPath: "MyStorage/AnotherStorage"))
    }

    func testThumbsDB() throws {
        // Used to overflow the stack. Several streams are longer than their chains, and entry 13 is
        // in the directory tree twice.
        let file = try CompoundFile(data: try getData(name: "_thumbs_bug_24", fileExtension: "db"))
        XCTAssertEqual([], file.warnings)
        let root = file.rootStorage
        XCTAssertEqual(18, root.orderedChildren.count)
        let unreadable: [String: CompoundFileError] = [
            "01": .chainTooShort(streamSize: 3537, available: 2816),
            "2": .chainTooShort(streamSize: 3690, available: 3520),
            "21": .chainTooShort(streamSize: 3484, available: 3328),
            "5": .chainTooShort(streamSize: 3460, available: 2752),
            "7": .chainTooShort(streamSize: 2971, available: 2816),
            "8": .chainTooShort(streamSize: 3439, available: 2688),
        ]
        for (name, error) in unreadable {
            XCTAssertThrowsError(try root[name]!.readData(), name) { XCTAssertEqual(error, $0 as? CompoundFileError, name) }
            XCTAssertEqual(Data(), root[name]!.data)
        }
        XCTAssertEqual("255f77c91ef4daa87ecd3ee5ef72b4d8a1d0c0321911436044202606cbaea004", sha256(try root["Catalog"]!.readData()))
        let validation = file.validate()
        XCTAssertTrue(validation.contains(.entryReferencedMultipleTimes(entryID: 13)))
        XCTAssertTrue(validation.contains(.sectorInMultipleChains(sector: 0xD, mini: false)))
        XCTAssertEqual(6, validation.filter { if case .streamUnreadable = $0 { return true } else { return false } }.count)
    }

    func testDamagedDirectoryEntries() throws {
        do {
            // Entries 2 and 3 have invalid object types, but their siblings are still followed.
            let file = try CompoundFile(data: try getData(name: "CorruptedDoc_bug3547815", fileExtension: "doc"))
            XCTAssertEqual(["\u{05}DocumentSummaryInformation"], file.rootStorage.orderedChildren.map { $0.name })
            XCTAssertEqual([
                .entryOutOfRange(parentID: 2, entryID: 0x38),
                .invalidEntry(entryID: 2, error: .invalidEntryObjectType(objectType: 134)),
                .invalidEntry(entryID: 3, error: .invalidEntryObjectType(objectType: 255)),
                .unreachableEntry(entryID: 1),
                .unreachableEntry(entryID: 5),
            ], file.validate())

            // Entries outside the tree can still be read, as forensic tools need. They match the same
            // streams in the less damaged copy of this file.
            XCTAssertFalse(file.isReachable(entryID: 1))
            let table = try file.getStorage(entryID: 1)
            XCTAssertEqual("1Table", table.name)
            XCTAssertEqual("0bebe0234418537de6fa5e971b2926b22d1e9b69385c94dc860b3296557220e4", sha256(try table.readData()))
            XCTAssertEqual("28f430b911a427fa7a5c59061f7373e40379d6701ceb6191592844b50a5c07f6", sha256(try file.getStorage(entryID: 5).readData()))
            XCTAssertThrowsError(try file.getStorage(entryID: 3)) {
                XCTAssertEqual(.invalidEntryObjectType(objectType: 255), $0 as? CompoundFileError)
            }
            XCTAssertThrowsError(try file.getStorage(entryID: 1000)) {
                XCTAssertEqual(.invalidEntryID(entryID: 1000), $0 as? CompoundFileError)
            }
            // The raw entry is still there for inspection.
            XCTAssertEqual("\u{05}SummaryInformation", try file.directoryEntry(3).name)
            XCTAssertEqual(255, try file.directoryEntry(3).rawObjectType)
        }
        do {
            let file = try CompoundFile(data: try getData(name: "CorruptedDoc_bug3547815_B", fileExtension: "doc"))
            XCTAssertEqual(["1Table", "\u{01}CompObj", "WordDocument", "\u{05}SummaryInformation", "\u{05}DocumentSummaryInformation"],
                           file.rootStorage.orderedChildren.map { $0.name })
            XCTAssertEqual([.entryOutOfRange(parentID: 2, entryID: 0x57)], file.validate())
            XCTAssertEqual("0bebe0234418537de6fa5e971b2926b22d1e9b69385c94dc860b3296557220e4", sha256(try file.rootStorage["1Table"]!.readData()))
        }
    }

    /// A version 4 file stores 64-bit sizes, so a damaged one can give an entry any size up to the largest. The checks and
    /// the forensic functions work with such sizes without overflowing.
    func testSizesNearTheLimit() throws {
        let valid = try getData(name: "edge_v4", fileExtension: "cfb")
        let original = try CompoundFile(data: valid)
        let sizes: [UInt64] = [.max, .max - 4094, .max - 4095, UInt64(Int64.max) + 1, UInt64(Int64.max), UInt64(Int64.max) - 4094, 1 << 62]
        for entryID in 0..<UInt32(original.directoryEntryCount) {
            let sector = Int(original.directorySectorLocations[Int(entryID) / 32])
            let offset = valid.startIndex + (sector + 1) * 4096 + Int(entryID) % 32 * 128
            for size in sizes {
                for unallocated in [false, true] where !(unallocated && entryID == 0) {
                    let context = "entry \(entryID), size \(size), unallocated \(unallocated)"
                    var data = valid
                    withUnsafeBytes(of: size.littleEndian) { data.replaceSubrange((offset + 120)..<(offset + 128), with: $0) }
                    if unallocated {
                        data[offset + 66] = 0
                    }
                    let file = try CompoundFile(data: data)
                    let warnings = file.validate()
                    XCTAssertGreaterThan(file.unusedBytes(includingZeros: true).count, 0, context)

                    // Only as much is recovered as the file holds.
                    for former in file.formerEntries() {
                        if let recovered = file.recoverData(of: former) {
                            XCTAssertLessThanOrEqual(recovered.data.count, data.count, context)
                        }
                    }

                    if entryID == 0 {
                        // The mini stream's chain gives its length, so the streams in it can still be read.
                        try assertStreams(file, readable: Array(RobustnessTests.edgeStreams.keys), context: context)
                        XCTAssertThrowsError(try file.rootStorage.readData(), context)
                        XCTAssertThrowsError(try file.rootStorage.openStream(), context)
                    } else if !unallocated, original.directoryEntries[Int(entryID)].objectType == .streamObject {
                        XCTAssertEqual([.streamUnreadable(entryID: entryID, error: .streamTooLarge(streamSize: size))], warnings, context)
                        let stream = try file.getStorage(entryID: entryID)
                        XCTAssertThrowsError(try stream.readData(), context) {
                            XCTAssertEqual(.streamTooLarge(streamSize: size), $0 as? CompoundFileError, context)
                        }
                        XCTAssertThrowsError(try stream.openStream(), context)
                        XCTAssertThrowsError(try stream.readData(offset: Int.max, count: 1), context)
                    }
                }
            }
        }
    }

    func testDIFAT() throws {
        do {
            let (data, streamSize) = makeLargeFile(cyclicDIFAT: false)
            let file = try CompoundFile(data: data)
            XCTAssertEqual([], file.warnings)
            XCTAssertEqual([], file.validate())
            XCTAssertEqual([109, 237], file.difatSectorLocations)
            XCTAssertEqual(240, file.fatSectorLocations.count)
            let stream = file.rootStorage["Big"]!
            XCTAssertEqual(UInt64(streamSize), stream.count)
            let contents = try stream.readData()
            XCTAssertEqual(streamSize, contents.count)
            // Each sector is filled with its number's low byte.
            for (index, sector) in [0, 1, 1000, 30_000, streamSize / 512 - 1].map({ ($0, $0 + 243) }) {
                XCTAssertEqual(UInt8(truncatingIfNeeded: sector), contents[index * 512])
                XCTAssertEqual(UInt8(truncatingIfNeeded: sector), contents[index * 512 + 511])
            }
            XCTAssertEqual(contents[123_456..<133_456], try stream.readData(offset: 123_456, count: 10_000))
            let opened = try stream.openStream()
            XCTAssertEqual(1, opened.fragmentCount)
            XCTAssertEqual(contents[15_000_000..<15_100_000], try opened.readData(offset: 15_000_000, count: 100_000))
        }
        do {
            // The first DIFAT sector refers to itself, so the last 4 FAT sectors can't be found.
            let file = try CompoundFile(data: makeLargeFile(cyclicDIFAT: true).data)
            XCTAssertEqual([.chainCycle(chain: .difat, sector: 109)] + (236..<240).map { .fatSectorMissing(index: $0, location: CompoundFileSector.FREESECT) },
                           file.warnings)
            XCTAssertThrowsError(try file.rootStorage["Big"]!.readData()) {
                XCTAssertEqual(.unexpectedSectorValue(sector: 30_208, value: CompoundFileSector.FREESECT), $0 as? CompoundFileError)
            }
            // The part of the stream that the FAT still describes can be read.
            XCTAssertEqual(512, try file.rootStorage["Big"]!.readData(offset: 0, count: 512).count)
        }
    }

    // MARK: - Helpers

    private func crafted(_ name: String) throws -> CompoundFile {
        return try CompoundFile(data: try getData(name: name, fileExtension: "cfb"))
    }

    private func assertStreams(_ file: CompoundFile, readable: [String], unreadable: [String: CompoundFileError] = [:],
                               missing: Set<String> = [], context: String = "", line: UInt = #line) throws {
        for path in readable {
            guard let storage = file.storage(atPath: path) else {
                XCTFail("\(context): \(path) is missing", line: line)
                continue
            }
            XCTAssertEqual(RobustnessTests.edgeStreams[path], sha256(try storage.readData()), "\(context): \(path)", line: line)
        }
        for (path, error) in unreadable {
            XCTAssertThrowsError(try file.storage(atPath: path)!.readData(), "\(context): \(path)", line: line) {
                XCTAssertEqual(error, $0 as? CompoundFileError, "\(context): \(path)", line: line)
            }
        }
        for path in missing {
            XCTAssertNil(file.storage(atPath: path), "\(context): \(path)", line: line)
        }
    }

    /// A version 3 file with one large stream, "Big", which needs 240 FAT sectors, so 2 DIFAT sectors (at
    /// 109 and 237). If `cyclicDIFAT`, the first DIFAT sector's next pointer refers to itself.
    private func makeLargeFile(cyclicDIFAT: Bool) -> (data: Data, streamSize: Int) {
        let sectorCount = 240 * 128
        let fatSectors = Array(0..<109) + Array(110..<237) + Array(238..<242)
        let directorySector = 242
        let streamStart = 243
        let streamSize = (sectorCount - streamStart) * 512

        var fat = [UInt32](repeating: CompoundFileSector.FREESECT, count: sectorCount)
        for sector in fatSectors {
            fat[sector] = CompoundFileSector.FATSECT
        }
        fat[109] = CompoundFileSector.DIFSECT
        fat[237] = CompoundFileSector.DIFSECT
        fat[directorySector] = CompoundFileSector.ENDOFCHAIN
        for sector in streamStart..<(sectorCount - 1) {
            fat[sector] = UInt32(sector + 1)
        }
        fat[sectorCount - 1] = CompoundFileSector.ENDOFCHAIN

        var data = Data(count: (sectorCount + 1) * 512)
        data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            func put16(_ value: UInt16, _ offset: Int) { bytes.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt16.self) }
            func put32(_ value: UInt32, _ offset: Int) { bytes.storeBytes(of: value.littleEndian, toByteOffset: offset, as: UInt32.self) }
            func sectorOffset(_ sector: Int) -> Int { (sector + 1) * 512 }

            // Header.
            for (i, byte) in [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1].enumerated() {
                bytes[i] = UInt8(byte)
            }
            put16(0x003E, 24)
            put16(0x0003, 26)
            put16(0xFFFE, 28)
            put16(9, 30)
            put16(6, 32)
            put32(UInt32(fatSectors.count), 44)
            put32(UInt32(directorySector), 48)
            put32(4096, 56)
            put32(CompoundFileSector.ENDOFCHAIN, 60)
            put32(109, 68)
            put32(2, 72)
            for i in 0..<109 {
                put32(UInt32(fatSectors[i]), 76 + i * 4)
            }

            // DIFAT sectors.
            for i in 0..<127 {
                put32(UInt32(fatSectors[109 + i]), sectorOffset(109) + i * 4)
            }
            put32(cyclicDIFAT ? 109 : 237, sectorOffset(109) + 508)
            for i in 0..<127 {
                put32(i < 4 ? UInt32(fatSectors[236 + i]) : CompoundFileSector.FREESECT, sectorOffset(237) + i * 4)
            }
            put32(CompoundFileSector.ENDOFCHAIN, sectorOffset(237) + 508)

            // FAT sectors.
            for (index, sector) in fatSectors.enumerated() {
                for i in 0..<128 {
                    put32(fat[index * 128 + i], sectorOffset(sector) + i * 4)
                }
            }

            // Directory: the root and one stream; the other two entries are unallocated.
            let directory = sectorOffset(directorySector)
            for (i, unit) in "Root Entry".utf16.enumerated() {
                put16(unit, directory + i * 2)
            }
            put16(22, directory + 64)
            bytes[directory + 66] = 5
            bytes[directory + 67] = 1
            put32(CompoundFileStreamID.NOSTREAM, directory + 68)
            put32(CompoundFileStreamID.NOSTREAM, directory + 72)
            put32(1, directory + 76)
            put32(CompoundFileSector.ENDOFCHAIN, directory + 116)
            let entry = directory + 128
            for (i, unit) in "Big".utf16.enumerated() {
                put16(unit, entry + i * 2)
            }
            put16(8, entry + 64)
            bytes[entry + 66] = 2
            bytes[entry + 67] = 1
            put32(CompoundFileStreamID.NOSTREAM, entry + 68)
            put32(CompoundFileStreamID.NOSTREAM, entry + 72)
            put32(CompoundFileStreamID.NOSTREAM, entry + 76)
            put32(UInt32(streamStart), entry + 116)
            put32(UInt32(streamSize), entry + 120)
            for unallocated in [directory + 256, directory + 384] {
                put32(CompoundFileStreamID.NOSTREAM, unallocated + 68)
                put32(CompoundFileStreamID.NOSTREAM, unallocated + 72)
                put32(CompoundFileStreamID.NOSTREAM, unallocated + 76)
            }

            // Stream contents.
            for sector in streamStart..<sectorCount {
                let start = sectorOffset(sector)
                UnsafeMutableRawBufferPointer(rebasing: bytes[start..<(start + 512)])
                    .initializeMemory(as: UInt8.self, repeating: UInt8(truncatingIfNeeded: sector))
            }
        }
        return (data, streamSize)
    }
}

func sha256(_ data: Data) -> String {
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
