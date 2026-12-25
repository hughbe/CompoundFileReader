# CompoundFileReader

Swift package to read and write compound files (Structured Storage files), documented in [MS-CFB](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-cfb/): the container used by .msg, .doc, .xls, .ppt, .msi, Thumbs.db and many other formats.

- **Fast.** Opening a file only reads its header and finds the sectors that describe it. The FAT, directory and streams are read in place from the file's bytes when needed, and nothing is copied until you read a stream.
- **Robust.** Damaged files never crash or hang the reader. Reading a stream whose sectors are broken throws an error rather than return wrong data, and the rest of the file can still be read.
- **Thorough.** For validators and forensic tools, `validate()` checks the whole file against the specification, and every structure of the file can be inspected.
- **Writes files too.** `CompoundFileWriter` builds a file from storages and streams, or copies an existing file so you can change it.

## Installation

Add the following line to your project's SwiftPM dependencies:
```swift
.package(url: "https://github.com/hughbe/CompoundFileReader", from: "2.1.7"),
```

## Reading streams

```swift
import CompoundFileReader

let file = try CompoundFile(contentsOf: URL(fileURLWithPath: "<path-to-file>"))

// Find a stream by name, or by path. Names are matched exactly, or failing that ignoring case.
if let stream = file.rootStorage["WordDocument"] {
    let data = try stream.readData()

    // Read part of a stream, or into your own buffer with read(into:offset:).
    let header = try stream.readData(offset: 0, count: 32)

    // For many reads at different offsets, open the stream first: its sector chain is followed and checked
    // once, and each read then takes a fraction of a microsecond however large the stream is.
    let opened = try stream.openStream()
    let record = try opened.readData(offset: 1_234_567, count: 16)
}
let name = try file.storage(atPath: "__recip_version1.0_#00000000/__substg1.0_3001001F")?.readData()

// List a storage's children, in directory order or by name.
for child in file.rootStorage.orderedChildren {
    print(child.name, child.isStream ? child.count : 0)
}

print(file.rootStorage)
```

A `CompoundFile` never changes after it is opened, so it and its storages and streams can be used from several threads at once.

`CompoundFile(contentsOf:)` memory-maps the file where the system considers that safe, so that opening a large file is fast. The file must not be changed while it is open: if another process truncates it, reading the missing part crashes the process. If that could happen, pass `memoryMapped: false` to read the whole file into memory instead, or open it with `CompoundFile(data:)`.

## Writing files

`CompoundFileWriter` holds a tree of storages and streams, and writes it as a compound file.

```swift
var writer = CompoundFileWriter()
writer.root.addStream("__properties_version1.0", data: properties)
writer.root.addStorage("__recip_version1.0_#00000000") { recipient in
    recipient.addStream("__substg1.0_3001001F", data: name)
}
let data = try writer.data()
try writer.write(to: url)
```

To change a file, copy it into a writer, change the tree, and write it again:

```swift
var writer = try CompoundFileWriter(copying: CompoundFile(contentsOf: url))
writer.root["Old stream"] = nil
writer.root.addStream("New stream", data: data)
try writer.write(to: url)
```

Copying a damaged file throws an error if one of its streams can't be read, if a storage is in the directory tree more than once, or if storages are nested more than 512 levels deep.

Names are compared ignoring case, as the specification compares them, so `root["Data"]` and `root["DATA"]` are the same entry. A name has 1 to 31 UTF-16 code units and can't contain "/", "\\", ":" or "!". `data()` throws a `CompoundFileWriterError` if a name breaks these rules.

The writer writes version 3 files, with 512-byte sectors, unless you pass `version: .version4`. A stream in a version 3 file can hold at most 2 GB.

The file is built in memory and written in one pass. Each stream is stored in consecutive sectors, and streams under 4096 bytes go in the mini stream, as the specification requires. Writing a 41 MB file with 2,040 streams takes about 40 ms on an Apple Silicon Mac. The same tree always gives the same bytes: times that you don't set are written as zero, and the directory is ordered by name.

## Damaged files

Opening is lenient: damaged header fields that the specification fixes for each version (the sector sizes and mini stream cutoff) are replaced by the right values, and the chains that describe the file are followed as far as they make sense. Each defect is recorded in `warnings`. Only a file without the compound file signature, or with neither a known version nor a known sector size, can't be opened.

Reading a stream is strict: it throws a `CompoundFileError` that says what is wrong, such as `chainTooShort` or `cycleInChain`, rather than return wrong data.

```swift
let file = try CompoundFile(data: data)
for warning in file.validate() {
    print(warning) // "The stream of entry 6 can't be read: cycleInChain(sector: 0)."
}
```

`CompoundFileWarning` and `CompoundFileError` are `Hashable` and `Sendable`, so warnings can be collected in a set, compared, or passed between tasks.

## Low-level access

Every structure in the file can be read as stored:

- the header as stored (`header`), the values used to read the file where they differ because the header is damaged (`majorVersion`, `sectorSize`, `miniStreamCutoffSize`), and the sectors of the FAT, DIFAT, Mini FAT, directory and mini stream (`fatSectorLocations` and so on);
- the FAT and Mini FAT (`fat`, `fatEntry(_:)`, `miniFAT`, `miniFATEntry(_:)`), and the sectors the FAT marks free (`freeSectorLocations`);
- every directory entry, including unallocated entries and entries that are not in the directory tree (`directoryEntries`, `directoryEntry(_:)`, `getStorage(entryID:)`, `isReachable(entryID:)`);
- raw sectors and mini sectors (`readSector(_:)`, `readMiniSector(_:)`), the chain of any stream (`sectorChain()`), and how fragmented it is (`openStream().fragmentCount`).

As well as defects, `validate()` reports what an earlier version of the file may have left behind: chains that continue after their stream ends (`chainLongerThanStream`), unallocated directory entries that still hold a name or data (`unallocatedEntryNotEmpty`), entries that are not in the directory tree (`unreachableEntry`), and header counts that don't match the file (`headerCountMismatch`).

## What a file holds from earlier versions

When a writer deletes or shortens a stream, it usually marks the stream's sectors free without clearing them, and marks its directory entry unallocated without clearing its name. These methods find what is left:

- `unusedBytes(includingZeros:)` lists the bytes that no stream or structure uses: the end of each stream's last sector or mini sector, free and orphaned sectors and mini sectors, and, in a version 4 file, the rest of the header's sector. Ranges of only zeros are left out by default.
- `formerEntries()` lists directory entries that are marked unallocated but still hold a name, start sector or size, and valid entries that the directory tree doesn't reach.
- `recoverData(of:)` reads a former entry's data. It follows the entry's chain if the FAT or Mini FAT still holds it, and otherwise reads the sectors after its start sector in order. It says which sectors a current stream now uses, since their bytes were probably written over.

```swift
for unused in file.unusedBytes() {
    for run in unused.text() {
        print(unused.kind, unused.fileRange, run.string)
    }
}
for former in file.formerEntries() {
    if let recovered = file.recoverData(of: former) {
        print(former.entry.name, recovered.method, recovered.data.count)
    }
}
```

`text()` uses DataStream's `TextRun`, which finds UTF-16 and single-byte text.

## Migrating from 1.x

- `CompoundFile.rootStorage` is now read-only. To pass it `inout`, copy it first: `var storage = file.rootStorage`.
- Prefer `storage[name]` to `storage.children[name]`: it finds one child without building a dictionary of them all.
- Prefer `readData()` to `data`, which returns empty data when a stream can't be read.
- `CompoundFileObjectType.unknownOrAllocated` is now `unknownOrUnallocated`.
- `CompoundFileError` no longer has cases for header fields that can be worked out (`invalidByteOrder`, `invalidSectorShift`, `invalidMiniSectorShift`, `invalidMiniStreamCutoffSize`, `invalidNumberOfDirectorySectors`), nor the cases that were never thrown (`invalidEntryColorFlag`, `invalidEntryStartSectorLocation`, `invalidEntryStreamSize`). Files with those defects now open, with `invalidHeaderField` warnings.
