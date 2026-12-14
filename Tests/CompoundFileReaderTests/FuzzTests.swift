//
//  FuzzTests.swift
//
//
//  A damaged compound file must make CompoundFileReader throw or warn, never crash or hang. These tests damage small
//  real files where it matters most (the header, FAT, DIFAT, directory and mini FAT sectors) with the values that
//  matter there: sector special values, out-of-range sector numbers, sizes and entry IDs. Then they use the whole API on
//  the result: opening, validating, walking the tree, reading every stream (whole, in pieces and through a stream),
//  sector chains, and the allocation tables.
//
//  Each run is the same. The default takes a few seconds; set FUZZ_ITERATIONS for a long run, for example
//  FUZZ_ITERATIONS=100000 swift test --filter FuzzTests.
//

import CompoundFileReader
import Foundation
import XCTest

final class FuzzTests: XCTestCase {
    /// SplitMix64: the same sequence on every platform, so a failure can be reproduced.
    struct Generator: RandomNumberGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private static var iterations: Int {
        return ProcessInfo.processInfo.environment["FUZZ_ITERATIONS"].flatMap(Int.init) ?? 1_500
    }

    /// Small files of both versions, with storages, mini streams and Unicode names.
    private static let seedNames: [(String, String)] = [
        ("testgood", "ole"), ("oleWithDirs", "ole"), ("MultipleStorage2", "cfs"), ("unicode", "dat"), ("1", "dat"),
        ("edge_v4", "cfb"), ("english.presets", "doc"),
    ]

    /// [MS-CFB] 2.1 special sector numbers, and numbers just in and out of range.
    private static func interestingWord(sectorCount: Int, using g: inout Generator) -> UInt32 {
        let count = UInt32(truncatingIfNeeded: sectorCount)
        return [0xFFFF_FFFF, 0xFFFF_FFFE, 0xFFFF_FFFD, 0xFFFF_FFFC, 0xFFFF_FFFA, 0, 1, 2, count &- 1, count, count &+ 1,
                0x7FFF_FFFF, 0x8000_0000, 0x1000, 0xFFFF].randomElement(using: &g)!
    }

    /// The byte ranges worth damaging: the header and the sectors that hold the file's structure.
    private static func targets(of data: Data) -> [Range<Int>] {
        var ranges = [0..<min(512, data.count)]
        guard let file = try? CompoundFile(data: data) else {
            return ranges
        }

        let structural = file.fatSectorLocations + file.directorySectorLocations + file.miniFATSectorLocations + file.difatSectorLocations
        for sector in structural {
            let start = (Int(sector) + 1) * file.sectorSize
            if start < data.count {
                ranges.append(start..<min(data.count, start + file.sectorSize))
            }
        }
        return ranges
    }

    private static func mutate(_ data: Data, targets: [Range<Int>], sectorCount: Int, using g: inout Generator) -> Data {
        var bytes = [UInt8](data)
        for _ in 0..<Int.random(in: 1...6, using: &g) {
            // Mostly somewhere structural; sometimes anywhere.
            let range = Int.random(in: 0..<5, using: &g) == 0 || targets.isEmpty ? 0..<bytes.count : targets.randomElement(using: &g)!
            guard !range.isEmpty, range.upperBound <= bytes.count else {
                continue
            }

            switch Int.random(in: 0..<6, using: &g) {
            case 0:
                bytes[Int.random(in: range, using: &g)] ^= UInt8(1) << UInt8.random(in: 0...7, using: &g)
            case 1, 2:
                // A 32-bit field: sector numbers, sizes, entry IDs and counts are all 4 bytes, 4-byte aligned.
                let offset = (Int.random(in: range, using: &g) / 4) * 4
                guard offset + 4 <= bytes.count else {
                    continue
                }
                let value = interestingWord(sectorCount: sectorCount, using: &g)
                for k in 0..<4 {
                    bytes[offset + k] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(k)))
                }
            case 3:
                bytes[Int.random(in: range, using: &g)] = UInt8.random(in: 0...255, using: &g)
            case 4:
                // A 16-bit field, such as the sector shift, a name length or an object type.
                let offset = (Int.random(in: range, using: &g) / 2) * 2
                guard offset + 2 <= bytes.count else {
                    continue
                }
                let value = [UInt16(0), 1, 3, 5, 9, 12, 0x40, 0x41, 0xFFFF].randomElement(using: &g)!
                bytes[offset] = UInt8(truncatingIfNeeded: value)
                bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
            default:
                // Truncation, as with a partly copied file.
                bytes.removeLast(Int.random(in: 0...min(bytes.count, 2048), using: &g))
            }
        }
        return Data(bytes)
    }

    /// Everything a reader of the file might do.
    private static func exercise(_ data: Data, using g: inout Generator) {
        guard let file = try? CompoundFile(data: data) else {
            return
        }

        _ = file.warnings
        _ = file.validate()
        _ = file.fat
        _ = file.miniFAT
        _ = file.freeSectorLocations
        for _ in 0..<4 {
            _ = try? file.readSector(UInt32.random(in: 0...UInt32(max(1, file.sectorCount + 2)), using: &g))
            _ = try? file.readMiniSector(UInt32.random(in: 0...64, using: &g))
            _ = try? file.sectorChain(start: UInt32.random(in: 0...UInt32(max(1, file.sectorCount + 2)), using: &g), mini: Bool.random(using: &g))
        }

        let entryCount = min(file.directoryEntryCount, 512)
        for id in 0..<UInt32(entryCount) {
            _ = try? file.directoryEntry(id)
            _ = file.isReachable(entryID: id)
            guard let storage = try? file.getStorage(entryID: id) else {
                continue
            }

            _ = storage.name
            _ = storage.description
            _ = storage.orderedChildren.count
            _ = try? storage.sectorChain()
            guard storage.isStream || storage.isRoot else {
                continue
            }

            // Whole, in pieces, and through a stream; a claimed size can be anything.
            if storage.count <= 1 << 20 {
                _ = try? storage.readData()
            }
            // The claimed size can be anything, up to 2^64 - 1.
            let count = Int(clamping: min(storage.count, 1 << 40))
            _ = try? storage.readData(offset: Int.random(in: -8...(count + 8), using: &g), count: Int.random(in: -8...4096, using: &g))
            if let stream = try? storage.openStream() {
                _ = stream.fragmentCount
                _ = try? stream.readData(offset: Int.random(in: -8...(count + 8), using: &g), count: Int.random(in: -8...4096, using: &g))
            }
        }

        _ = file.rootStorage.orderedChildren.count
        _ = file.storage(atPath: "a/b")
        _ = file.directoryEntries.count
    }

    func testDamagedFiles() throws {
        let seeds = try Self.seedNames.map { try getData(name: $0.0, fileExtension: $0.1) }
        let targets = seeds.map(Self.targets(of:))
        let sectorCounts = seeds.map { (try? CompoundFile(data: $0))?.sectorCount ?? 0 }
        var g = Generator(state: 0xCFB)
        for _ in 0..<Self.iterations {
            let index = Int.random(in: 0..<seeds.count, using: &g)
            let damaged = Self.mutate(seeds[index], targets: targets[index], sectorCount: sectorCounts[index], using: &g)
            Self.exercise(damaged, using: &g)
        }
    }

    /// The seeds themselves read, so the damage starts from valid files.
    func testSeedsAreValid() throws {
        for (name, fileExtension) in Self.seedNames {
            let file = try CompoundFile(data: try getData(name: name, fileExtension: fileExtension))
            XCTAssertFalse(file.rootStorage.orderedChildren.isEmpty, name)
        }
    }
}
