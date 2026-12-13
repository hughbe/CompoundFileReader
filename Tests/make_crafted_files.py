#!/usr/bin/env python3
"""Minimal [MS-CFB] writer for generating valid and deliberately corrupted test files.

Generates into the directory given as argv[1]. Each generated file is listed in
crafted/MANIFEST.txt with what it exercises and what a correct reader should do.
"""
import os
import random
import struct
import sys

ENDOFCHAIN, FREESECT, FATSECT, DIFSECT, NOSTREAM = 0xFFFFFFFE, 0xFFFFFFFF, 0xFFFFFFFD, 0xFFFFFFFC, 0xFFFFFFFF


def cfb_key(name):
    return (len(name), name.upper())


class Node:
    def __init__(self, name, typ, data=b""):
        self.name, self.typ, self.data = name, typ, data
        self.children = []
        self.id = None
        self.left = self.right = self.child = NOSTREAM
        self.start, self.size = 0, len(data)


def build(entries, version=3, tamper=None):
    """entries: list of (path, bytes or None). None => storage. Returns bytes."""
    ss = 512 if version == 3 else 4096
    root = Node("Root Entry", 5)
    nodes = {"": root}
    for path, data in entries:
        parts = path.strip("/").split("/")
        for i in range(len(parts)):
            p = "/".join(parts[: i + 1])
            if p not in nodes:
                last = i == len(parts) - 1
                n = Node(parts[i], 2 if (last and data is not None) else 1, data if last and data is not None else b"")
                nodes["/".join(parts[:i])].children.append(n)
                nodes[p] = n
    order = []

    def number(n):
        n.id = len(order)
        order.append(n)
        for c in n.children:
            number(c)

    number(root)

    def tree(lst):  # balanced BST over the CFB ordering
        if not lst:
            return NOSTREAM
        mid = len(lst) // 2
        m = lst[mid]
        m.left, m.right = tree(lst[:mid]), tree(lst[mid + 1:])
        return m.id

    for n in order:
        n.child = tree(sorted(n.children, key=lambda c: cfb_key(c.name)))

    # mini stream
    mini, minifat = bytearray(), []
    big = []
    for n in order:
        if n.typ == 2 and 0 < len(n.data) < 4096:
            k = (len(n.data) + 63) // 64
            n.start = len(mini) // 64
            minifat += [n.start + i + 1 for i in range(k - 1)] + [ENDOFCHAIN]
            mini += n.data.ljust(k * 64, b"\0")
        elif n.typ == 2 and len(n.data) >= 4096:
            big.append(n)
        elif n.typ == 2:
            n.start = ENDOFCHAIN
    root.size = len(mini)

    sectors = []  # list of bytes, index = sector number
    fat = []

    def alloc(blob):
        if not blob:
            return ENDOFCHAIN
        k = (len(blob) + ss - 1) // ss
        first = len(sectors)
        for i in range(k):
            sectors.append(blob[i * ss:(i + 1) * ss].ljust(ss, b"\0"))
            fat.append(first + i + 1 if i < k - 1 else ENDOFCHAIN)
        return first

    for n in big:
        n.start = alloc(n.data)
    root.start = alloc(bytes(mini)) if mini else ENDOFCHAIN
    mfat_blob = struct.pack("<%dI" % len(minifat), *minifat)
    minifat_start = alloc(mfat_blob) if minifat else ENDOFCHAIN
    nminifat = (len(mfat_blob) + ss - 1) // ss if minifat else 0

    dirblob = bytearray()
    for n in order:
        nm = n.name.encode("utf-16-le")
        e = nm.ljust(64, b"\0") + struct.pack("<HBB", len(nm) + 2, n.typ, 1)
        e += struct.pack("<III", n.left, n.right, n.child) + b"\0" * 16 + b"\0" * 4 + b"\0" * 16
        e += struct.pack("<IQ", n.start if n.typ != 1 else 0, n.size)
        dirblob += e
    per = ss // 128
    while len(dirblob) % ss:
        dirblob += (b"\0" * 64 + struct.pack("<HBB", 0, 0, 0) + struct.pack("<III", NOSTREAM, NOSTREAM, NOSTREAM)
                    + b"\0" * 48)
    dir_start = alloc(bytes(dirblob))
    ndirsect = len(dirblob) // ss

    # FAT + DIFAT sizing (fixed point)
    epf = ss // 4
    nfat = ndifat = 0
    while True:
        total = len(sectors) + nfat + ndifat
        need_fat = (total + epf - 1) // epf
        need_difat = 0 if need_fat <= 109 else (need_fat - 109 + epf - 2) // (epf - 1)
        if need_fat == nfat and need_difat == ndifat:
            break
        nfat, ndifat = need_fat, need_difat
    fat_start = len(sectors)
    fat += [FATSECT] * nfat
    difat_start = len(sectors) + nfat
    fat += [DIFSECT] * ndifat
    fat += [FREESECT] * (nfat * epf - len(fat))
    fat_locs = list(range(fat_start, fat_start + nfat))
    for i in range(nfat):
        sectors.append(struct.pack("<%dI" % epf, *fat[i * epf:(i + 1) * epf]))
    rest = fat_locs[109:]
    for i in range(ndifat):
        chunk = rest[i * (epf - 1):(i + 1) * (epf - 1)]
        chunk += [FREESECT] * (epf - 1 - len(chunk))
        nxt = difat_start + i + 1 if i < ndifat - 1 else ENDOFCHAIN
        sectors.append(struct.pack("<%dI" % epf, *(chunk + [nxt])))
    head_difat = (fat_locs[:109] + [FREESECT] * 109)[:109]

    hdr = struct.pack("<Q", 0xE11AB1A1E011CFD0) + b"\0" * 16
    hdr += struct.pack("<HHHHH", 0x3E, version, 0xFFFE, 9 if version == 3 else 12, 6) + b"\0" * 6
    hdr += struct.pack("<IIIIIIIII", 0 if version == 3 else ndirsect, nfat, dir_start, 0, 4096,
                       minifat_start, nminifat, difat_start if ndifat else ENDOFCHAIN, ndifat)
    hdr += struct.pack("<109I", *head_difat)
    hdr = hdr.ljust(ss, b"\0")
    out = bytearray(hdr + b"".join(sectors))
    info = dict(ss=ss, order=order, dir_start=dir_start, fat_start=fat_start, ndifat=ndifat,
                difat_start=difat_start, minifat_start=minifat_start)
    if tamper:
        tamper(out, info)
    return bytes(out)


def dir_off(info, sid):
    # directory is allocated contiguously
    ss = info["ss"]
    return ss + (info["dir_start"]) * ss + sid * 128


def set32(b, off, v):
    b[off:off + 4] = struct.pack("<I", v)


def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    rnd = random.Random(1234)
    blob = lambda n: bytes(rnd.getrandbits(8) for _ in range(n)) if n < 100000 else os.urandom(n)
    manifest = []

    def emit(name, data, what, expect):
        open(os.path.join(out, name), "wb").write(data)
        manifest.append("%s\t%s\t%s" % (name, expect, what))

    simple = [("A", blob(10)), ("B", blob(4095)), ("C", blob(4096)), ("D", blob(0)), ("S/E", blob(5000)),
              ("S/F", blob(64)), ("S/T/G", blob(1))]
    emit("edge_v3.cfb", build(simple, 3), "4095/4096 cutoff, empty stream, nested storages (v3)", "valid")
    emit("edge_v4.cfb", build(simple, 4), "same, version 4 (4096-byte sectors)", "valid")

    # Scale: many small streams (msg-like) -> directory + mini stream heavy
    for n in (500, 2000, 8000):
        emit("many_%d.cfb" % n, build([("s%05d" % i, blob(200)) for i in range(n)], 3),
             "%d small (mini-stream) streams in root" % n, "valid")
    # Scale: big streams -> FAT chain + DIFAT
    for mb in (1, 8, 32):
        emit("big_%dmb_v3.cfb" % mb, build([("big", os.urandom(mb << 20))], 3),
             "one %d MiB stream, v3%s" % (mb, " (needs DIFAT sectors)" if mb >= 8 else ""), "valid")
    emit("big_32mb_v4.cfb", build([("big", os.urandom(32 << 20))], 4), "one 32 MiB stream, v4", "valid")
    emit("big_600mb_v4.cfb" if os.environ.get("HUGE") else "skip", b"", "", "")

    # Root mini stream smaller than cutoff: root.data must still come from the FAT
    emit("small_root.cfb", build([("x", blob(100))], 3), "root (mini stream container) size < 4096", "valid")

    # --- corruptions ---
    def cyc_sibling(b, info):  # entry 1's right sibling -> itself
        set32(b, dir_off(info, 1) + 72, 1)
    emit("cyc_sibling.cfb", build(simple, 3, cyc_sibling), "right sibling points at itself", "reject")

    def cyc_child(b, info):  # storage S child -> root
        sid = [n.id for n in info["order"] if n.name == "S"][0]
        set32(b, dir_off(info, sid) + 76, 0)
    emit("cyc_child.cfb", build(simple, 3, cyc_child), "storage's child points back at root", "reject")

    def short_chain(b, info):  # stream C claims 1 MB but chain is 8 sectors
        sid = [n.id for n in info["order"] if n.name == "C"][0]
        b[dir_off(info, sid) + 120:dir_off(info, sid) + 128] = struct.pack("<Q", 1 << 20)
    emit("short_chain.cfb", build(simple, 3, short_chain), "stream size larger than its FAT chain", "reject")

    def bad_start(b, info):
        sid = [n.id for n in info["order"] if n.name == "C"][0]
        set32(b, dir_off(info, sid) + 116, 0x00FFFFFF)
    emit("bad_start.cfb", build(simple, 3, bad_start), "start sector beyond end of file", "reject")

    def bad_mini_start(b, info):
        sid = [n.id for n in info["order"] if n.name == "A"][0]
        set32(b, dir_off(info, sid) + 116, 0x0FFFFFFF)
    emit("bad_mini_start.cfb", build(simple, 3, bad_mini_start), "mini start sector beyond mini stream", "reject")

    def fat_cycle(b, info):  # make stream C's chain loop: second sector -> first
        sid = [n.id for n in info["order"] if n.name == "C"][0]
        start = struct.unpack_from("<I", b, dir_off(info, sid) + 116)[0]
        ss = info["ss"]
        set32(b, ss + info["fat_start"] * ss + (start + 1) * 4, start)
    emit("fat_cycle.cfb", build(simple, 3, fat_cycle), "cycle in a stream's FAT chain", "reject")

    def child_oob(b, info):
        set32(b, dir_off(info, 0) + 76, 0x00100000)
    emit("child_oob.cfb", build(simple, 3, child_oob), "root child id beyond directory", "reject")

    def huge_v4(b, info):
        sid = [n.id for n in info["order"] if n.name == "C"][0]
        b[dir_off(info, sid) + 120:dir_off(info, sid) + 128] = struct.pack("<Q", 1 << 62)
    emit("huge_size_v4.cfb", build(simple, 4, huge_v4), "v4 stream size 2^62", "reject")

    def dir_cycle(b, info):  # directory chain loops on itself (FAT of last dir sector -> first)
        ss = info["ss"]
        set32(b, ss + info["fat_start"] * ss + info["dir_start"] * 4, info["dir_start"])
    emit("dir_chain_cycle.cfb", build([("s%03d" % i, blob(10)) for i in range(20)], 3, dir_cycle),
         "directory sector chain is cyclic", "reject")

    def root_not_root(b, info):
        b[dir_off(info, 0) + 66] = 1
    emit("root_type.cfb", build(simple, 3, root_not_root), "entry 0 has object type storage, not root", "reject")

    def ministream_free(b, info):  # first minifat entry FREESECT mid-chain
        ss = info["ss"]
        set32(b, ss + info["minifat_start"] * ss + 4, FREESECT)
    emit("minifat_free.cfb", build(simple, 3, ministream_free), "MiniFAT chain hits FREESECT", "reject")

    def difat_cycle(b, info):
        ss = info["ss"]
        set32(b, ss + info["difat_start"] * ss + ss - 4, info["difat_start"])
    emit("difat_cycle.cfb", build([("big", os.urandom(32 << 20))], 3, difat_cycle), "DIFAT chain (4 sectors) points to itself",
         "reject")

    def name_len(b, info):
        b[dir_off(info, 1) + 64:dir_off(info, 1) + 66] = struct.pack("<H", 66)
    emit("bad_name_len.cfb", build(simple, 3, name_len), "name length 66 (>64)", "reject")

    def truncate(b, info):
        del b[len(b) // 2:]
    emit("truncated.cfb", build(simple, 3, truncate), "file truncated to half", "reject")

    os.remove(os.path.join(out, "skip"))
    manifest = [m for m in manifest if not m.startswith("skip")]
    open(os.path.join(out, "MANIFEST.txt"), "w").write("\n".join(manifest) + "\n")


if __name__ == "__main__":
    main()
