//
//  APITests.swift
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

final class APITests: XCTestCase {
    private func customMsg() throws -> CompoundFile {
        return try CompoundFile(data: try getData(name: "custom", fileExtension: "msg"))
    }

    func testLookup() throws {
        let file = try customMsg()
        let root = file.rootStorage
        XCTAssertEqual(74, root.children.count)
        XCTAssertEqual(74, root.orderedChildren.count)

        // Every child is found by name, and by the same name in another case.
        for child in root.orderedChildren {
            XCTAssertEqual(child.entryID, root[child.name]?.entryID, child.name)
            XCTAssertEqual(child.entryID, root[child.name.lowercased()]?.entryID, child.name)
            XCTAssertEqual(child.entryID, root.children[child.name]?.entryID, child.name)
        }
        XCTAssertNil(root["__substg1.0_FFFF001F"])
        XCTAssertNil(root[""])

        let path = "__recip_version1.0_#00000000/__substg1.0_3001001F"
        XCTAssertEqual("__substg1.0_3001001F", file.storage(atPath: path)?.name)
        XCTAssertEqual(file.storage(atPath: path)?.entryID, root.storage(atPath: "/" + path + "/")?.entryID)
        XCTAssertNil(file.storage(atPath: "__recip_version1.0_#00000000/missing"))
        XCTAssertEqual(0, file.storage(atPath: "")?.entryID)
    }

    func testPartialReads() throws {
        let file = try customMsg()
        // One stream in regular sectors and one in the mini stream.
        for name in ["__substg1.0_10090102", "__properties_version1.0"] {
            let stream = file.rootStorage[name]!
            XCTAssertEqual(name == "__properties_version1.0", stream.usesMiniStream)
            let all = try stream.readData()
            XCTAssertEqual(Int(stream.count), all.count)
            for (offset, count) in [(0, 0), (0, 1), (63, 2), (64, 64), (511, 2), (512, 1000), (all.count - 1, 1), (100, all.count - 100)] {
                XCTAssertEqual(all[offset..<(offset + count)], try stream.readData(offset: offset, count: count), "\(name) \(offset) \(count)")
                var buffer = [UInt8](repeating: 0xAA, count: count)
                try buffer.withUnsafeMutableBytes { try stream.read(into: $0, offset: offset) }
                XCTAssertEqual([UInt8](all[offset..<(offset + count)]), buffer)
            }
            for (offset, count) in [(-1, 1), (0, all.count + 1), (all.count, 1), (1, -1)] {
                XCTAssertThrowsError(try stream.readData(offset: offset, count: count)) {
                    XCTAssertEqual(.invalidRange(offset: offset, count: count, streamSize: stream.count), $0 as? CompoundFileError)
                }
            }
        }
    }

    func testOpenStream() throws {
        let file = try customMsg()
        for name in ["__substg1.0_10090102", "__properties_version1.0", "__substg1.0_0037001F"] {
            let storage = file.rootStorage[name]!
            let stream = try storage.openStream()
            let all = try storage.readData()
            XCTAssertEqual(all.count, stream.count)
            XCTAssertEqual(all, stream.readData())
            var rng = SystemRandomNumberGenerator()
            for _ in 0..<500 {
                let offset = Int.random(in: 0...all.count, using: &rng)
                let count = Int.random(in: 0...(all.count - offset), using: &rng)
                XCTAssertEqual(all[offset..<(offset + count)], try stream.readData(offset: offset, count: count), "\(name) \(offset) \(count)")
            }
            XCTAssertThrowsError(try stream.readData(offset: all.count, count: 1))
            XCTAssertThrowsError(try stream.readData(offset: -1, count: 1))
            XCTAssertThrowsError(try stream.readData(offset: 0, count: -1))
        }
        // The root storage's stream is the mini stream.
        XCTAssertEqual(try file.rootStorage.readData(), try file.rootStorage.openStream().readData())
        XCTAssertThrowsError(try file.rootStorage["__recip_version1.0_#00000000"]!.openStream())

        // A broken chain is found when the stream is opened.
        let damaged = try CompoundFile(data: try getData(name: "fat_cycle", fileExtension: "cfb"))
        XCTAssertThrowsError(try damaged.rootStorage["C"]!.openStream()) { XCTAssertEqual(.cycleInChain(sector: 0), $0 as? CompoundFileError) }
        XCTAssertEqual(0, try damaged.rootStorage["D"]!.openStream().count)
    }

    func testTestSHA256() throws {
        // The tests' own SHA-256, used where CryptoKit isn't available, against FIPS 180-4's examples.
        func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        XCTAssertEqual("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855", hex(TestSHA256.hash(data: Data())))
        XCTAssertEqual("ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", hex(TestSHA256.hash(data: Data("abc".utf8))))
        XCTAssertEqual("248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
                       hex(TestSHA256.hash(data: Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))))
        let data = try getData(name: "custom", fileExtension: "msg")
        XCTAssertEqual("\([UInt8](SHA256.hash(data: data)))", "\(TestSHA256.hash(data: data))")
    }

    func testLowLevelAccess() throws {
        let data = try getData(name: "custom", fileExtension: "msg")
        let file = try CompoundFile(data: data)
        XCTAssertEqual([], file.validate())
        XCTAssertEqual(3, file.header.majorVersion)
        XCTAssertEqual(512, file.sectorSize)
        XCTAssertEqual(64, file.miniSectorSize)
        XCTAssertEqual((data.count - 1) / 512, file.sectorCount)

        XCTAssertEqual(data[512..<1024], try file.readSector(0))
        XCTAssertThrowsError(try file.readSector(UInt32(file.sectorCount)))

        // The FAT marks its own sectors.
        for sector in file.fatSectorLocations {
            XCTAssertEqual(CompoundFileSector.FATSECT, file.fatEntry(sector))
        }
        let fat = file.fat
        XCTAssertGreaterThanOrEqual(fat.count, file.sectorCount)
        XCTAssertEqual(fat[5], file.fatEntry(5))
        XCTAssertEqual(CompoundFileSector.FREESECT, file.fatEntry(CompoundFileSector.ENDOFCHAIN))
        for sector in file.freeSectorLocations {
            XCTAssertEqual(CompoundFileSector.FREESECT, fat[Int(sector)])
        }
        XCTAssertEqual(file.miniFAT.count, min(file.miniSectorCapacity, file.miniFATSectorLocations.count * 128))

        // Directory entries.
        XCTAssertEqual(file.directoryEntryCount, file.directoryEntries.count)
        XCTAssertEqual(file.directorySectorLocations.count * 4, file.directoryEntryCount)
        let rootEntry = try file.directoryEntry(0)
        XCTAssertEqual("Root Entry", rootEntry.name)
        XCTAssertEqual(.rootStorageObject, rootEntry.objectType)
        XCTAssertEqual(file.miniStreamSectorLocations, try file.sectorChain(start: rootEntry.startSectorLocation, mini: false))
        XCTAssertThrowsError(try file.directoryEntry(UInt32(file.directoryEntryCount)))

        // A stream's sectors hold its data.
        let stream = file.rootStorage["__substg1.0_10090102"]!
        let chain = try stream.sectorChain()
        XCTAssertEqual((Int(stream.count) + 511) / 512, chain.count)
        XCTAssertEqual(try file.readSector(chain[1]), try stream.readData(offset: 512, count: 512))
        let miniStream = file.rootStorage["__properties_version1.0"]!
        let miniChain = try miniStream.sectorChain()
        XCTAssertEqual((Int(miniStream.count) + 63) / 64, miniChain.count)
        XCTAssertEqual(try file.readMiniSector(miniChain[2]), try miniStream.readData(offset: 128, count: 64))
        XCTAssertEqual(miniChain[1], file.miniFATEntry(miniChain[0]))
        XCTAssertTrue(file.isReachable(entryID: stream.entryID))

        // Storage metadata.
        XCTAssertEqual(stream.entry.startSectorLocation, chain[0])
        XCTAssertTrue(stream.isStream)
        XCTAssertFalse(stream.isStorage)
        let recipient = file.rootStorage["__recip_version1.0_#00000000"]!
        XCTAssertTrue(recipient.isStorage)
        XCTAssertEqual(recipient.entry.clsid, recipient.clsid)
    }

    func testConcurrentReads() throws {
        let file = try customMsg()
        @Sendable func readAll() -> [String: Data] {
            var result = [String: Data]()
            var queue = [file.rootStorage]
            while let storage = queue.popLast() {
                for child in storage.orderedChildren {
                    if child.isStorage {
                        queue.append(child)
                    } else {
                        result["\(child.entryID)"] = child.data
                    }
                }
            }
            return result
        }
        let expected = readAll()
        XCTAssertEqual(275, expected.count)

        /// Counts mismatches from several threads; the lock makes it safe to share.
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func add(_ value: Int) { lock.lock(); count += value; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let mismatches = Counter()
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            mismatches.add(readAll() == expected ? 0 : 1)
        }
        XCTAssertEqual(0, mismatches.value)
    }

    func testOpenFromURLWithoutMapping() throws {
        let url = Bundle.module.url(forResource: "custom", withExtension: "msg")!
        let mapped = try CompoundFile(contentsOf: url)
        let read = try CompoundFile(contentsOf: url, memoryMapped: false)
        for (a, b) in zip(mapped.rootStorage.orderedChildren, read.rootStorage.orderedChildren) where a.isStream {
            XCTAssertEqual(try a.readData(), try b.readData())
        }
    }

    func testOpenFromURL() throws {
        let url = Bundle.module.url(forResource: "custom", withExtension: "msg")!
        let file = try CompoundFile(contentsOf: url)
        XCTAssertEqual(74, file.rootStorage.orderedChildren.count)
    }

    /// The file's low-level records are Sendable, so they can be shared between tasks. This doesn't compile if they aren't.
    func testLowLevelTypesAreSendable() throws {
        func requireSendable<Value: Sendable>(_ value: Value) -> Value { value }
        let file = try customMsg()
        XCTAssertEqual(file.header.majorVersion, requireSendable(file.header).majorVersion)
        let root = requireSendable(file.rootStorage.entry)
        XCTAssertEqual(.rootStorageObject, requireSendable(root.objectType!))
        _ = requireSendable(root.colorFlag!)
    }
}
