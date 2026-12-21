# ``CompoundFileReader``

Read and write compound files, the container inside .msg, .doc, .xls, .ppt, .msi and many other formats.

## Overview

A compound file, defined in [MS-CFB](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-cfb/), is a small file system in one file: storages that hold streams and other storages. ``CompoundFile`` opens one, and its ``CompoundFile/rootStorage`` leads to everything else.

```swift
let file = try CompoundFile(contentsOf: url)

if let stream = file.rootStorage["WordDocument"] {
    let data = try stream.readData()
}

for child in file.rootStorage.orderedChildren {
    print(child.name, child.isStream ? child.count : 0)
}
```

Opening is fast: only the header and the sectors that describe the file are read, and streams are read in place when asked for. A ``CompoundFile`` never changes after it is opened, so it, its storages and its streams can be used from several threads at once.

### Writing files

``CompoundFileWriter`` holds a tree of storages and streams in its ``CompoundFileWriter/root``, and writes it as a compound file with ``CompoundFileWriter/data()``. To change an existing file, copy it with ``CompoundFileWriter/init(copying:)``, change the tree, and write it again.

### Damaged files

Opening is lenient, and records each defect it works around in ``CompoundFile/warnings``. Reading a stream is strict: it throws a ``CompoundFileError`` rather than return wrong data. ``CompoundFile/validate()`` checks the whole file against the specification, for validators and forensic tools.

## Topics

### Reading a file

- ``CompoundFile``
- ``CompoundFileStorage``
- ``CompoundFileStream``

### Writing a file

- ``CompoundFileWriter``
- ``CompoundFileWriterError``

### Damage and validation

- ``CompoundFileError``
- ``CompoundFileWarning``

### The file's structures

- ``CompoundFileHeader``
- ``CompoundFileDirectoryEntry``
- ``CompoundFileObjectType``
- ``ColorFlag``
- ``CompoundFileSector``
- ``CompoundFileStreamID``

### What earlier versions left behind

- ``CompoundFileUnusedBytes``
- ``CompoundFileFormerEntry``
- ``CompoundFileRecoveredData``
