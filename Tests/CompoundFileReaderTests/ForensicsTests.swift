//
//  ForensicsTests.swift
//  CompoundFileReaderTests
//

@testable import CompoundFileReader
import XCTest

final class ForensicsTests: XCTestCase {
    /// `count` bytes of `text` repeated.
    private func text(_ text: String, count: Int) -> Data {
        let unit = Data(text.utf8)
        var data = Data()
        while data.count < count {
            data.append(unit)
        }
        return data.prefix(count)
    }

    /// A file with three big and three small streams, all in the root storage.
    private func makeFile() throws -> Data {
        var writer = CompoundFileWriter()
        for index in 1 ... 3 {
            writer.root.addStream("Big\(index)", data: text("Big stream \(index). ", count: 5000))
            writer.root.addStream("Small\(index)", data: text("Small stream \(index). ", count: 100))
        }
        return try writer.data()
    }

    private func uint32(_ data: Data, _ offset: Int) -> UInt32 {
        return data.subdata(in: offset ..< offset + 4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
    }

    private func setUInt32(_ data: inout Data, _ offset: Int, _ value: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(offset ..< offset + 4, with: $0) }
    }

    /// Deletes stream `name`, a leaf of the directory tree, as a writer that leaves the entry's name might: the
    /// entry is marked unallocated, and its parent's or sibling's pointer to it is cleared. If `freeChain`, its
    /// sectors are also marked free in the FAT or Mini FAT.
    private func delete(_ name: String, in data: inout Data, freeChain: Bool) throws -> UInt32 {
        let file = try CompoundFile(data: data)
        let entry = try XCTUnwrap(file.directoryEntries.first { $0.name == name })
        XCTAssertEqual(entry.leftSiblingID, CompoundFileStreamID.NOSTREAM, "\(name) should be a leaf")
        XCTAssertEqual(entry.rightSiblingID, CompoundFileStreamID.NOSTREAM, "\(name) should be a leaf")
        func entryOffset(_ id: UInt32) -> Int {
            let perSector = file.sectorSize / 128
            return (Int(file.directorySectorLocations[Int(id) / perSector]) + 1) * file.sectorSize + Int(id) % perSector * 128
        }
        if freeChain {
            let mini = entry.streamSize < 4096
            for sector in try file.sectorChain(start: entry.startSectorLocation, mini: mini) {
                let perSector = file.sectorSize / 4
                let table = mini ? file.miniFATSectorLocations : file.fatSectorLocations
                let offset = (Int(table[Int(sector) / perSector]) + 1) * file.sectorSize + Int(sector) % perSector * 4
                setUInt32(&data, offset, CompoundFileSector.FREESECT)
            }
        }
        for other in file.directoryEntries {
            let base = entryOffset(other.id)
            for field in [68, 72, 76] where uint32(data, base + field) == entry.id {
                setUInt32(&data, base + field, CompoundFileStreamID.NOSTREAM)
            }
        }
        data[entryOffset(entry.id) + 66] = 0
        return entry.id
    }

    /// The names of the streams that are leaves of the root's tree.
    private func leaves(_ data: Data) throws -> [String] {
        return try CompoundFile(data: data).directoryEntries.filter {
            $0.objectType == .streamObject && $0.leftSiblingID == CompoundFileStreamID.NOSTREAM && $0.rightSiblingID == CompoundFileStreamID.NOSTREAM
        }.map(\.name)
    }

    func testAValidFileHasNoFormerEntries() throws {
        let file = try CompoundFile(data: try makeFile())
        XCTAssertTrue(file.formerEntries().isEmpty)
        // Streams of 5000 and 100 bytes don't fill their last sector and mini sector, but the writer clears the rest.
        XCTAssertTrue(file.unusedBytes().isEmpty)
        XCTAssertFalse(file.unusedBytes(includingZeros: true).filter { $0.kind == .afterStreamEnd }.isEmpty)
        XCTAssertFalse(file.unusedBytes(includingZeros: true).filter { $0.kind == .afterMiniStreamEnd }.isEmpty)
    }

    func testDeletedBigStreamIsRecoveredFromConsecutiveSectors() throws {
        var data = try makeFile()
        let name = try XCTUnwrap(try leaves(data).first { $0.hasPrefix("Big") })
        let id = try delete(name, in: &data, freeChain: true)
        let file = try CompoundFile(data: data)
        XCTAssertNil(file.rootStorage.children[name])

        let former = try XCTUnwrap(file.formerEntries().first { $0.entryID == id })
        XCTAssertEqual(former.state, .unallocated)
        XCTAssertEqual(former.entry.name, name)
        let recovered = try XCTUnwrap(file.recoverData(of: former))
        XCTAssertEqual(recovered.method, .consecutiveSectors)
        XCTAssertFalse(recovered.mini)
        XCTAssertTrue(recovered.sectorsInUse.isEmpty)
        XCTAssertEqual(recovered.data, text("Big stream \(name.dropFirst(3)). ", count: 5000))

        // Its sectors are now free, and hold its text.
        let free = file.unusedBytes().filter { $0.kind == .freeSectors }
        XCTAssertEqual(free.reduce(0) { $0 + $1.sectorCount }, recovered.sectors.count)
        XCTAssertTrue(free.flatMap { $0.text() }.contains { $0.string.contains("Big stream") })
    }

    func testDeletedSmallStreamIsRecoveredFromItsChain() throws {
        var data = try makeFile()
        let name = try XCTUnwrap(try leaves(data).first { $0.hasPrefix("Small") })
        let id = try delete(name, in: &data, freeChain: false)
        let file = try CompoundFile(data: data)

        let former = try XCTUnwrap(file.formerEntries().first { $0.entryID == id })
        let recovered = try XCTUnwrap(file.recoverData(of: former))
        XCTAssertEqual(recovered.method, .chain)
        XCTAssertTrue(recovered.mini)
        XCTAssertEqual(recovered.data, text("Small stream \(name.dropFirst(5)). ", count: 100))

        // Its mini sectors are still marked in use, but no stream reaches them.
        let orphaned = file.unusedBytes().filter { $0.kind == .orphanedMiniSectors }
        XCTAssertEqual(orphaned.reduce(0) { $0 + $1.sectorCount }, recovered.sectors.count)
    }

    func testUnusedBytesAfterAStreamEnd() throws {
        var data = try makeFile()
        let file = try CompoundFile(data: data)
        let stream = try XCTUnwrap(file.rootStorage.children["Big1"])
        let last = try XCTUnwrap(try stream.sectorChain().last)
        // Write text into the unused end of Big1's last sector.
        let offset = (Int(last) + 1) * file.sectorSize + 5000 % file.sectorSize + 10
        data.replaceSubrange(offset ..< offset + 12, with: Data("hidden words".utf8))

        let changed = try CompoundFile(data: data)
        let tail = try XCTUnwrap(changed.unusedBytes().first { $0.kind == .afterStreamEnd })
        XCTAssertEqual(tail.entryID, stream.entryID)
        XCTAssertEqual(tail.fileRange.lowerBound, UInt64(offset - 10))
        XCTAssertEqual(tail.text().map(\.string), ["hidden words"])
        XCTAssertEqual(try changed.rootStorage.children["Big1"]?.readData(), try stream.readData())
    }

    func testEveryTestFileReads() throws {
        // On every sample, the ranges don't overlap, and recovering every former entry doesn't throw or crash.
        let root = try XCTUnwrap(Bundle.module.resourceURL)
        let urls = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        var checked = 0
        for url in urls where !url.hasDirectoryPath {
            guard let file = try? CompoundFile(contentsOf: url) else {
                continue
            }
            let unused = file.unusedBytes(includingZeros: true)
            for (first, second) in zip(unused, unused.dropFirst()) {
                XCTAssertLessThanOrEqual(first.fileRange.upperBound, second.fileRange.lowerBound, url.lastPathComponent)
            }
            for former in file.formerEntries() {
                _ = file.recoverData(of: former)
            }
            checked += 1
        }
        XCTAssertGreaterThan(checked, 0)
    }
}
