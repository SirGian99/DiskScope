import Foundation

struct CacheMeta {
    let targetPath: String
    let scanDate: Date
    let capacityBytes: Int64
    let freeBytes: Int64
}

struct LoadedCache {
    let store: TreeStore
    let meta: CacheMeta
}

enum DiskCache {
    private static let magic: [UInt8] = Array("DSC3".utf8)
    private static let version: UInt32 = 3

    private static func cacheDirectory() -> URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true) else { return nil }
        let dir = base.appendingPathComponent("DiskScope/cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func cacheURL(for target: URL) -> URL? {
        guard let dir = cacheDirectory() else { return nil }
        let key = fnv1a(target.standardizedFileURL.path)
        return dir.appendingPathComponent(String(format: "%016llx.dscache", key))
    }

    private static func fnv1a(_ s: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x00000100000001B3
        }
        return hash
    }

    // MARK: - Save

    static func save(store: TreeStore, meta: CacheMeta, cancelled: () -> Bool) {
        guard let url = cacheURL(for: URL(fileURLWithPath: meta.targetPath)) else { return }
        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".tmp-\(getpid())")
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { return }
        var ok = false
        defer {
            close(fd)
            if !ok { unlink(tempURL.path) }
        }

        var header = Data()
        header.append(contentsOf: magic)
        append(&header, version)
        append(&header, meta.scanDate.timeIntervalSince1970.bitPattern)
        append(&header, UInt64(bitPattern: meta.capacityBytes))
        append(&header, UInt64(bitPattern: meta.freeBytes))
        let pathBytes = Array(meta.targetPath.utf8)
        append(&header, UInt16(min(pathBytes.count, Int(UInt16.max))))
        header.append(contentsOf: pathBytes.prefix(Int(UInt16.max)))
        append(&header, UInt32(store.nodeCount))
        append(&header, UInt32(store.nameCount))

        guard writeAll(fd: fd, header: header, cancelled: cancelled) else { return }
        var writeOK = true
        store.withRawBuffers { nodes, nodeCount, names, nameCount in
            if nodeCount > 0 {
                writeOK = writeAll(fd: fd, ptr: UnsafeRawPointer(nodes),
                                   count: nodeCount * TreeStore.nodeStride, cancelled: cancelled)
            }
            if writeOK && nameCount > 0 {
                writeOK = writeAll(fd: fd, ptr: UnsafeRawPointer(names),
                                   count: nameCount, cancelled: cancelled)
            }
        }
        guard writeOK, !cancelled() else { return }
        guard rename(tempURL.path, url.path) == 0 else { return }
        ok = true
    }

    private static func cleanupTempFiles(for url: URL) {
        let dir = url.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in entries where name.contains(".tmp-") {
            try? FileManager.default.removeItem(atPath: dir.appendingPathComponent(name).path)
        }
    }

    private static func writeAll(fd: Int32, header: Data, cancelled: () -> Bool) -> Bool {
        header.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return writeAll(fd: fd, ptr: base, count: raw.count, cancelled: cancelled)
        }
    }

    private static func writeAll(fd: Int32, ptr: UnsafeRawPointer, count: Int, cancelled: () -> Bool) -> Bool {
        let chunk = 4 * 1024 * 1024
        var offset = 0
        while offset < count {
            if cancelled() { return false }
            let n = min(chunk, count - offset)
            let written = write(fd, ptr.advanced(by: offset), n)
            if written < 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += written
        }
        return true
    }

    // MARK: - Load

    static func load(target: URL) -> LoadedCache? {
        guard let url = cacheURL(for: target) else { return nil }
        cleanupTempFiles(for: url)
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        let fileSize = Int(st.st_size)
        guard fileSize >= 34 else { return nil }

        var headerData = [UInt8](repeating: 0, count: 34)
        guard readExact(fd: fd, ptr: &headerData, count: 34) else { return nil }
        var magicMatches = true
        for i in 0..<4 where headerData[i] != magic[i] { magicMatches = false }
        let headerVersion = headerData[4..<8].withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self)) }
        if magicMatches && headerVersion != version {
            unlink(url.path)
            return nil
        }
        var parsed: (scanDate: Double, capacity: Int64, free: Int64, pathLen: Int)?
        headerData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count >= 34 else { return }
            for i in 0..<4 where raw[i] != magic[i] { return }
            var cursor = 4
            guard readU32(base, &cursor) == version else { return }
            let dateBits = readU64(base, &cursor)
            let cap = Int64(bitPattern: readU64(base, &cursor))
            let free = Int64(bitPattern: readU64(base, &cursor))
            let pathLen = Int(readU16(base, &cursor))
            parsed = (Double(bitPattern: dateBits), cap, free, pathLen)
        }
        guard let header = parsed else { return nil }
        guard header.pathLen <= 4096, fileSize >= 34 + header.pathLen + 8 else { return nil }
        var pathBytes = [UInt8](repeating: 0, count: header.pathLen)
        guard readExact(fd: fd, ptr: &pathBytes, count: header.pathLen) else { return nil }
        guard let storedPath = String(bytes: pathBytes, encoding: .utf8),
              storedPath == target.standardizedFileURL.path else { return nil }
        var countBytes = [UInt8](repeating: 0, count: 8)
        guard readExact(fd: fd, ptr: &countBytes, count: 8) else { return nil }
        var nodeCount = 0
        var nameCount = 0
        countBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var cursor = 0
            nodeCount = Int(readU32(base, &cursor))
            nameCount = Int(readU32(base, &cursor))
        }
        let offset = 34 + header.pathLen + 8
        guard nodeCount > 0, nodeCount < 1_000_000_000, nameCount >= 0, nameCount < 4_000_000_000,
              offset + nodeCount * TreeStore.nodeStride + nameCount == fileSize else { return nil }

        let nodeBuf = UnsafeMutablePointer<TreeStore.Node>.allocate(capacity: nodeCount)
        guard readExact(fd: fd, ptr: nodeBuf, count: nodeCount * TreeStore.nodeStride) else {
            nodeBuf.deallocate()
            return nil
        }
        let nameBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: max(nameCount, 1))
        if nameCount > 0, !readExact(fd: fd, ptr: nameBuf, count: nameCount) {
            nodeBuf.deallocate()
            nameBuf.deallocate()
            return nil
        }
        for i in 0..<nodeCount {
            if nodeBuf[i].flags & TreeStore.flagDirectory != 0 {
                nodeBuf[i].flags |= TreeStore.flagListed
            }
            nodeBuf[i].flags |= TreeStore.flagScanned
        }
        let store = TreeStore()
        store.adopt(nodes: nodeBuf, nodeCount: nodeCount, names: nameBuf, nameCount: nameCount)
        let meta = CacheMeta(targetPath: storedPath,
                             scanDate: Date(timeIntervalSince1970: header.scanDate),
                             capacityBytes: header.capacity, freeBytes: header.free)
        return LoadedCache(store: store, meta: meta)
    }

    private static func readExact(fd: Int32, ptr: UnsafeMutableRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = read(fd, ptr.advanced(by: offset), count - offset)
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            offset += n
        }
        return true
    }

    private static func readExact<T>(fd: Int32, ptr: UnsafeMutablePointer<T>, count: Int) -> Bool {
        readExact(fd: fd, ptr: UnsafeMutableRawPointer(ptr), count: count)
    }

    private static func readExact(fd: Int32, ptr: inout [UInt8], count: Int) -> Bool {
        ptr.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return false }
            return readExact(fd: fd, ptr: base, count: count)
        }
    }

    // MARK: - Primitive encode/decode

    private static func append(_ data: inout Data, _ value: UInt32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func append(_ data: inout Data, _ value: UInt64) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func append(_ data: inout Data, _ value: UInt16) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func readU16(_ base: UnsafeRawPointer, _ cursor: inout Int) -> UInt16 {
        let v = base.loadUnaligned(fromByteOffset: cursor, as: UInt16.self)
        cursor += 2
        return UInt16(littleEndian: v)
    }

    private static func readU32(_ base: UnsafeRawPointer, _ cursor: inout Int) -> UInt32 {
        let v = base.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
        cursor += 4
        return UInt32(littleEndian: v)
    }

    private static func readU64(_ base: UnsafeRawPointer, _ cursor: inout Int) -> UInt64 {
        let v = base.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
        cursor += 8
        return UInt64(littleEndian: v)
    }
}
