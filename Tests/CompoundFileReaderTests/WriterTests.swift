//
//  WriterTests.swift
//
//  Writes compound files and reads them back with CompoundFile, checking the contents and that validate() finds
//  nothing wrong.
//

import CompoundFileReader
import Foundation
import WindowsDataTypes
import XCTest

final class WriterTests: XCTestCase {
    /// Bytes that differ from stream to stream, so a stream read from the wrong sectors fails the comparison.
    private func bytes(_ count: Int, seed: Int = 0) -> Data {
        return Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ seed &* 7 &+ 1) })
    }

    /// Writes `writer`, reads the result back, and checks that it's valid and holds the same tree.
    @discardableResult
    private func roundTrip(_ writer: CompoundFileWriter, file: StaticString = #filePath, line: UInt = #line) throws -> CompoundFile {
        let data = try writer.data()
        let sectorSize = writer.version == .version3 ? 512 : 4096
        XCTAssertEqual(0, data.count % sectorSize, file: file, line: line)
        let compoundFile = try CompoundFile(data: data)
        XCTAssertEqual([], compoundFile.warnings, file: file, line: line)
        XCTAssertEqual([], compoundFile.validate(), file: file, line: line)
        XCTAssertEqual(writer.version.rawValue, compoundFile.majorVersion, file: file, line: line)
        try assertSame(writer.root, compoundFile.rootStorage, path: "", file: file, line: line)
        XCTAssertEqual(data, try writer.data(), "Writing the same tree twice gave different bytes", file: file, line: line)
        return compoundFile
    }

    private func assertSame(_ expected: CompoundFileWriter.Storage, _ actual: CompoundFileStorage, path: String, file: StaticString, line: UInt) throws {
        XCTAssertEqual(expected.clsid, actual.clsid, path, file: file, line: line)
        XCTAssertEqual(expected.stateBits, actual.stateBits, path, file: file, line: line)
        XCTAssertEqual(expected.names, actual.orderedChildren.map(\.name), path, file: file, line: line)
        for name in expected.names {
            let childPath = path + "/" + name
            guard let child = actual[name] else {
                XCTFail("\(childPath) is missing", file: file, line: line)
                continue
            }
            switch expected[name]! {
            case let .stream(data):
                XCTAssertTrue(child.isStream, childPath, file: file, line: line)
                XCTAssertEqual(data, try child.readData(), childPath, file: file, line: line)
            case let .storage(storage):
                XCTAssertTrue(child.isStorage, childPath, file: file, line: line)
                try assertSame(storage, child, path: childPath, file: file, line: line)
            }
        }
    }

    func testEmptyFile() throws {
        for version in [CompoundFileWriter.Version.version3, .version4] {
            let file = try roundTrip(CompoundFileWriter(version: version))
            XCTAssertTrue(file.rootStorage.orderedChildren.isEmpty)
            XCTAssertEqual("Root Entry", file.rootStorage.name)
            // The header, then one directory sector and one FAT sector.
            XCTAssertEqual(version == .version3 ? 3 * 512 : 3 * 4096, try CompoundFileWriter(version: version).data().count)
        }
    }

    func testStreamsOfEverySize() throws {
        // Sizes around the mini sector (64), the sector (512) and the mini stream cutoff (4096).
        let sizes = [0, 1, 63, 64, 65, 511, 512, 513, 4095, 4096, 4097, 8192, 100_000]
        for version in [CompoundFileWriter.Version.version3, .version4] {
            var writer = CompoundFileWriter(version: version)
            for (index, size) in sizes.enumerated() {
                writer.root.addStream("Stream \(size)", data: bytes(size, seed: index))
            }
            try roundTrip(writer)
        }
    }

    func testNestedStorages() throws {
        var writer = CompoundFileWriter()
        let clsid = GUID(0x0002_0D0B, 0x0000, 0x0000, [0xC0, 0, 0, 0, 0, 0, 0, 0x46])
        let created = Date(timeIntervalSince1970: 1_600_000_000)
        let modified = Date(timeIntervalSince1970: 1_700_000_000.5)
        writer.root.clsid = clsid
        writer.root.modifiedTime = modified
        writer.root.addStream("__properties_version1.0", data: bytes(200))
        writer.root.addStorage("__recip_version1.0_#00000000") { recipient in
            recipient.stateBits = 7
            recipient.creationTime = created
            recipient.modifiedTime = modified
            recipient.addStream("__substg1.0_3001001F", data: bytes(30, seed: 1))
            recipient.addStorage("Inner", clsid: clsid) { inner in
                inner.addStream("Large", data: self.bytes(20_000, seed: 2))
                inner.addStorage("Empty")
            }
        }
        let file = try roundTrip(writer)

        let recipient = try XCTUnwrap(file.rootStorage["__recip_version1.0_#00000000"])
        XCTAssertEqual(created, recipient.creationTime)
        XCTAssertEqual(modified.timeIntervalSince1970, try XCTUnwrap(recipient.modifiedTime).timeIntervalSince1970, accuracy: 1e-6)
        XCTAssertEqual(clsid, file.storage(atPath: "__recip_version1.0_#00000000/Inner")?.clsid)
        XCTAssertNil(file.rootStorage.creationTime, "The root's creation time must be zero")
        XCTAssertEqual(modified.timeIntervalSince1970, try XCTUnwrap(file.rootStorage.modifiedTime).timeIntervalSince1970, accuracy: 1e-6)
        let large = try XCTUnwrap(file.storage(atPath: "__recip_version1.0_#00000000/Inner/Large"))
        XCTAssertEqual(1, try large.openStream().fragmentCount, "Each stream is in consecutive sectors")
    }

    func testNamesIgnoreCaseAndAreSorted() throws {
        var storage = CompoundFileWriter.Storage()
        storage.addStream("data", data: Data([1]))
        storage.addStream("DATA", data: Data([2]))
        storage.addStream("b", data: Data())
        storage.addStream("aa", data: Data())
        storage.addStream("é", data: Data())
        storage.addStream("Ab", data: Data())
        XCTAssertEqual(5, storage.count)
        XCTAssertEqual(Data([2]), storage["Data"]?.data)
        XCTAssertEqual("DATA", storage.names.last)
        // By length, then by uppercase code unit.
        XCTAssertEqual(["b", "é", "aa", "Ab", "DATA"], storage.names)

        storage["b"] = nil
        XCTAssertNil(storage["B"])
        XCTAssertEqual(4, storage.count)
        try roundTrip(CompoundFileWriter(root: storage))
    }

    func testDirectoryTreeIsRedBlack() throws {
        for count in [1, 2, 3, 4, 5, 6, 7, 8, 9, 15, 16, 17, 31, 32, 33, 100] {
            var writer = CompoundFileWriter()
            for index in 0..<count {
                writer.root.addStream("Stream \(index)", data: Data([UInt8(truncatingIfNeeded: index)]))
            }
            let file = try roundTrip(writer)
            let entries = file.directoryEntries

            /// The number of black entries on every path from `id` down, or nil if paths differ or a red entry has a
            /// red child.
            func blackHeight(_ id: UInt32) -> Int? {
                guard id != CompoundFileStreamID.NOSTREAM else {
                    return 0
                }
                let entry = entries[Int(id)]
                if entry.colorFlag == .red {
                    for child in [entry.leftSiblingID, entry.rightSiblingID] where child != CompoundFileStreamID.NOSTREAM {
                        if entries[Int(child)].colorFlag == .red {
                            return nil
                        }
                    }
                }
                guard let left = blackHeight(entry.leftSiblingID), let right = blackHeight(entry.rightSiblingID), left == right else {
                    return nil
                }
                return left + (entry.colorFlag == .black ? 1 : 0)
            }
            let rootID = entries[0].childID
            XCTAssertEqual(.black, entries[Int(rootID)].colorFlag, "\(count) children")
            XCTAssertNotNil(blackHeight(rootID), "\(count) children")
        }
    }

    /// A child is found by its name whatever characters the name has, and by the name in another case.
    func testLookupOfEveryKindOfName() throws {
        let longest = String(repeating: "x", count: 31)
        let names = ["a", "Stream", "__substg1.0_0037001F", "Caf\u{E9}", "\u{416}\u{443}\u{440}", "\u{4E2D}\u{6587}", "\u{1F600}",
                     "\u{5}SummaryInformation", "\u{C3}\u{A9}", longest]
        var storage = CompoundFileWriter.Storage()
        for (index, name) in names.enumerated() {
            storage.addStream(name, data: Data([UInt8(index)]))
        }
        let root = try CompoundFile(data: CompoundFileWriter(root: storage).data()).rootStorage

        XCTAssertEqual(Set(names), Set(root.orderedChildren.map(\.name)))
        XCTAssertEqual(Set(names), Set(root.children.keys))
        for (index, name) in names.enumerated() {
            XCTAssertEqual(name, root[name]?.name)
            XCTAssertEqual(Data([UInt8(index)]), try root[name]?.readData(), name)
            XCTAssertEqual(name, root[name.uppercased()]?.name)
            XCTAssertEqual(name, root[name.lowercased()]?.name)
        }

        // The same characters, with the accent as a character of its own.
        XCTAssertEqual("Caf\u{E9}", root["Cafe\u{301}"]?.name)
        // "\u{E9}" is the bytes C3 A9 in UTF-8, which aren't the characters of the child named "\u{C3}\u{A9}".
        for missing in ["\u{E9}", "", "b", "Strean", "Caf\u{E8}", "Cafe", longest + "x", longest + "xx", String(repeating: "\u{E9}", count: 40)] {
            XCTAssertNil(root[missing], missing)
        }
    }

    func testNames() throws {
        let longest = String(repeating: "x", count: 31)
        var writer = CompoundFileWriter()
        writer.root.addStream(longest, data: Data())
        writer.root.addStream("\u{1F600}", data: Data())
        try roundTrip(writer)

        for name in ["", String(repeating: "x", count: 32), "a/b", "a\\b", "a:b", "a!b", String(repeating: "\u{1F600}", count: 16)] {
            var writer = CompoundFileWriter()
            writer.root.addStorage("Parent") { $0.addStream(name, data: Data()) }
            XCTAssertThrowsError(try writer.data(), name) { error in
                XCTAssertEqual(.invalidName(path: "Parent/" + name), error as? CompoundFileWriterError)
            }
        }
    }

    func testLargeStreamInVersion3() throws {
        var writer = CompoundFileWriter()
        // calloc gives this memory lazily, and the writer stops before reading it.
        writer.root.addStream("Big", data: Data(count: 0x8000_0001))
        XCTAssertThrowsError(try writer.data()) { error in
            XCTAssertEqual(.streamTooLarge(path: "Big", size: 0x8000_0001), error as? CompoundFileWriterError)
        }
    }

    func testFileThatNeedsDIFATSectors() throws {
        // A version 3 header lists 109 FAT sectors, covering 109 × 128 sectors of 512 bytes, about 7 MB.
        var writer = CompoundFileWriter()
        for index in 0..<9 {
            writer.root.addStream("Part \(index)", data: bytes(1_000_000, seed: index))
        }
        let file = try roundTrip(writer)
        XCTAssertGreaterThan(file.header.numberOfFATSectors, 109)
        XCTAssertEqual(1, file.header.numberOfDIFATSectors)
    }

    func testManyEntriesAndSmallStreams() throws {
        var writer = CompoundFileWriter()
        for storageIndex in 0..<20 {
            writer.root.addStorage("Storage \(storageIndex)") { storage in
                for streamIndex in 0..<50 {
                    storage.addStream("Stream \(streamIndex)", data: self.bytes(streamIndex * 37, seed: storageIndex))
                }
            }
        }
        try roundTrip(writer)
    }

    func testCopyingFiles() throws {
        let resources = try XCTUnwrap(Bundle.module.resourceURL)
        let urls = FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil)!.compactMap { $0 as? URL }
        var copied = 0
        for url in urls where !url.hasDirectoryPath {
            guard let file = try? CompoundFile(contentsOf: url), let writer = try? CompoundFileWriter(copying: file) else {
                // Damaged files whose streams can't all be read can't be copied.
                continue
            }
            try roundTrip(writer)
            copied += 1
        }
        XCTAssertGreaterThan(copied, 20)
    }

    /// In a damaged directory a storage can be inside itself, or in two storages. Copying it would never end, or would
    /// take twice as long with each level.
    func testCopyingAStorageThatIsRepeated() throws {
        var writer = CompoundFileWriter()
        writer.root.addStorage("A") { $0.addStorage("B") { $0.addStorage("C") } }
        writer.root.addStorage("D") { $0.addStream("E", data: self.bytes(10)) }
        let original = try writer.data()
        let file = try CompoundFile(data: original)
        func id(_ path: String) throws -> UInt32 {
            return try XCTUnwrap(file.storage(atPath: path)).entryID
        }
        // The storage whose child changes, the storage it now names, and the storage that's then repeated.
        for (path, child) in [("A/B/C", "A/B"), ("A/B/C", "A/B/C"), ("D", "A/B")] {
            var data = original
            let entryID = Int(try id(path)), childID = try id(child)
            let sector = Int(file.directorySectorLocations[entryID / 4])
            let offset = (sector + 1) * 512 + entryID % 4 * 128 + 76
            data.replaceSubrange(offset ..< offset + 4, with: withUnsafeBytes(of: childID.littleEndian) { Data($0) })
            let damaged = try CompoundFile(data: data)
            if path == child {
                // An entry that names itself as its child has no children.
                XCTAssertNoThrow(try CompoundFileWriter(copying: damaged))
                continue
            }
            XCTAssertThrowsError(try CompoundFileWriter(copying: damaged), "\(path) holds \(child)") {
                XCTAssertEqual(.repeatedStorage(entryID: childID), $0 as? CompoundFileError)
            }
        }
        XCTAssertNoThrow(try CompoundFileWriter(copying: file))
    }

    /// Storages can be copied to 512 levels. Entry IDs follow the levels here, because each storage holds one other.
    func testCopyingDeeplyNestedStorages() throws {
        func nested(_ levels: Int) throws -> Data {
            var storage = CompoundFileWriter.Storage()
            for _ in 0..<levels {
                var outer = CompoundFileWriter.Storage()
                outer.addStorage("A", storage)
                storage = outer
            }
            return try CompoundFileWriter(root: storage).data()
        }
        let data = try nested(512)
        XCTAssertEqual(data, try CompoundFileWriter(copying: CompoundFile(data: data)).data())
        XCTAssertThrowsError(try CompoundFileWriter(copying: CompoundFile(data: nested(513)))) {
            XCTAssertEqual(.storagesTooDeep(entryID: 513), $0 as? CompoundFileError)
        }
    }

    func testWriteToURL() throws {
        var writer = CompoundFileWriter()
        writer.root.addStream("Contents", data: bytes(5_000))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cfb")
        defer { try? FileManager.default.removeItem(at: url) }
        try writer.write(to: url)
        let file = try CompoundFile(contentsOf: url)
        XCTAssertEqual(bytes(5_000), try file.rootStorage["Contents"]?.readData())
    }

    func testWritingIsFast() throws {
        // A file like a large .msg: 2,000 small streams, and 40 attachments of 1 MB.
        var writer = CompoundFileWriter()
        for index in 0..<2_000 {
            writer.root.addStream("__substg1.0_\(index)", data: bytes(100 + index % 300))
        }
        let attachment = bytes(1_000_000)
        for index in 0..<40 {
            writer.root.addStorage("__attach_version1.0_#\(index)") { $0.addStream("__substg1.0_37010102", data: attachment) }
        }
        let start = Date()
        let data = try writer.data()
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(data.count, 40_000_000)
        print("Wrote \(data.count) bytes in \(Int(elapsed * 1000)) ms")
        XCTAssertEqual([], try CompoundFile(data: data).validate())
    }
}
