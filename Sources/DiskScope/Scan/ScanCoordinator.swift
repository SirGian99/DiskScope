import Foundation
import SwiftUI

private struct DirKey: Hashable {
    let dev: Int32
    let ino: UInt64
}

private final class VisitedDirs {
    private let lock = NSLock()
    private var set: Set<DirKey>

    init(_ initial: Set<DirKey> = []) {
        set = initial
    }

    func claimAll(_ keys: [(dev: Int32, ino: UInt64)]) -> [Bool] {
        guard !keys.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        return keys.map { key in
            guard key.ino != 0 else { return true }
            return set.insert(DirKey(dev: key.dev, ino: key.ino)).inserted
        }
    }
}

final class ScanCoordinator: ObservableObject {
    enum Phase: Equatable { case idle, loadingCache, scanning, done, cancelled }

    enum Freshness: Equatable {
        case live
        case cached(Date)
        case stale(Date, driftBytes: Int64)
    }

    @Published var rootID: Int32?
    @Published var phase: Phase = .idle
    @Published var scanTarget: URL?
    @Published var filesScanned: Int = 0
    @Published var bytesScanned: Int64 = 0
    @Published var currentPath: String = ""
    @Published var refreshTick: Int = 0
    @Published var capacityBytes: Int64 = 0
    @Published var freeBytes: Int64 = 0
    @Published private(set) var freshness: Freshness = .live

    var crossMountPoints = false

    private let treeLock = NSLock()
    private let workQueue = DispatchQueue(label: "io.diskscope.scan", qos: .userInitiated)
    private let poolQueue = DispatchQueue(label: "io.diskscope.pool", qos: .userInitiated, attributes: .concurrent)
    private let workerCount = max(4, min(16, ProcessInfo.processInfo.activeProcessorCount))

    private var store: TreeStore?
    private var rootPath = "/"

    private var generation = 0
    private var cancelRequested = false
    private var bgFiles = 0
    private var bgBytes: Int64 = 0
    private var bgPath = ""
    private var lastFlush = Date.distantPast

    private var treeIsFromCache = false
    private var cacheMeta: CacheMeta?
    private var refreshingNodes = Set<Int32>()
    private var saveEpoch = 0
    private var saveWorkItem: DispatchWorkItem?

    // MARK: - Reading

    func sortedChildren(of id: Int32) -> [NodeRow] {
        treeLock.lock()
        guard let store else { treeLock.unlock(); return [] }
        var rows: [NodeRow] = []
        var child = store.node(id).firstChild
        while child >= 0 {
            let n = store.node(child)
            rows.append(NodeRow(id: child,
                                name: store.name(child),
                                size: n.size,
                                isDirectory: n.flags & TreeStore.flagDirectory != 0,
                                inaccessible: n.flags & TreeStore.flagInaccessible != 0,
                                scanned: n.flags & TreeStore.flagScanned != 0))
            child = n.nextSibling
        }
        treeLock.unlock()
        rows.sort { a, b in
            a.size != b.size ? a.size > b.size
                : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return rows
    }

    func row(_ id: Int32) -> NodeRow? {
        treeLock.lock()
        defer { treeLock.unlock() }
        guard let store, id >= 0, Int(id) < store.nodeCount else { return nil }
        let n = store.node(id)
        return NodeRow(id: id,
                       name: store.name(id),
                       size: n.size,
                       isDirectory: n.flags & TreeStore.flagDirectory != 0,
                       inaccessible: n.flags & TreeStore.flagInaccessible != 0,
                       scanned: n.flags & TreeStore.flagScanned != 0)
    }

    func isDirectory(_ id: Int32) -> Bool {
        treeLock.lock()
        defer { treeLock.unlock() }
        guard let store, id >= 0, Int(id) < store.nodeCount else { return false }
        return store.isDirectory(id)
    }

    func parent(of id: Int32) -> Int32? {
        treeLock.lock()
        defer { treeLock.unlock() }
        guard let store, id >= 0, Int(id) < store.nodeCount else { return nil }
        let p = store.node(id).parent
        return p >= 0 ? p : nil
    }

    func path(of id: Int32) -> String {
        treeLock.lock()
        defer { treeLock.unlock() }
        return pathLocked(id)
    }

    private func pathLocked(_ id: Int32) -> String {
        guard let store, id >= 0, Int(id) < store.nodeCount else { return rootPath }
        var parts: [String] = []
        var cur = id
        while cur >= 0 {
            let n = store.node(cur)
            if n.parent < 0 { break }
            parts.append(store.name(cur))
            cur = n.parent
        }
        if parts.isEmpty { return rootPath }
        let suffix = parts.reversed().joined(separator: "/")
        return rootPath == "/" ? "/" + suffix : rootPath + "/" + suffix
    }

    // MARK: - Entry points

    func open(_ target: URL) {
        let gen = beginGeneration()
        phase = .loadingCache
        scanTarget = target
        resetProgress()

        workQueue.async { [weak self] in
            guard let self else { return }
            if let cache = DiskCache.load(target: target) {
                DispatchQueue.main.async {
                    guard self.isCurrent(gen) else { return }
                    self.applyLoadedCache(cache, target: target)
                }
            } else {
                DispatchQueue.main.async {
                    guard self.isCurrent(gen) else { return }
                    self.startScan(target, generation: gen)
                }
            }
        }
    }

    func rescan() {
        guard let target = scanTarget else { return }
        let gen = beginGeneration()
        startScan(target, generation: gen)
    }

    func scan(_ target: URL) {
        let gen = beginGeneration()
        startScan(target, generation: gen)
    }

    func cancel() {
        treeLock.lock()
        cancelRequested = true
        treeLock.unlock()
    }

    // MARK: - Full scan

    private func startScan(_ target: URL, generation gen: Int) {
        let displayName = (try? target.resourceValues(forKeys: [.volumeNameKey]))?.volumeName
            ?? target.lastPathComponent
        let identity = Self.identity(of: target.path)
        let newStore = TreeStore()
        let rootID = newStore.allocateNode(name: displayName, parent: -1,
                                           flags: TreeStore.flagDirectory,
                                           size: 0, mtime: identity.mtime)

        treeLock.lock()
        saveEpoch += 1
        store = newStore
        rootPath = target.standardizedFileURL.path
        refreshingNodes.removeAll()
        treeIsFromCache = false
        treeLock.unlock()

        self.rootID = rootID
        scanTarget = target
        phase = .scanning
        freshness = .live
        resetProgress()
        readCapacity(of: target)

        let visited = VisitedDirs(identity.ino != 0 ? [DirKey(dev: identity.dev, ino: identity.ino)] : [])

        runPool(initial: [rootID], visited: visited, rootDeviceID: identity.dev,
                stopAt: rootID,
                shouldContinue: { [weak self] in self?.isCurrent(gen) ?? false }) { [weak self] in
            guard let self else { return }
            let cancelled = self.wasCancelled()
            let (f, b) = self.progressSnapshot()
            let capacity = self.readLiveCapacity(of: target)
            self.treeLock.lock()
            self.store?.shrink()
            self.treeLock.unlock()
            DispatchQueue.main.async {
                guard self.isCurrent(gen) else { return }
                self.treeLock.lock()
                if let store = self.store {
                    var n = store.node(rootID)
                    n.flags |= TreeStore.flagScanned
                    store.setNode(rootID, n)
                }
                self.treeLock.unlock()
                self.filesScanned = f
                self.bytesScanned = b
                self.phase = cancelled ? .cancelled : .done
                self.refreshTick &+= 1
                if !cancelled {
                    self.freshness = .live
                    self.saveCache(target: target, capacity: capacity.total, free: capacity.free)
                }
            }
        }
    }

    // MARK: - Worker pool

    private func runPool(initial: [Int32],
                         visited: VisitedDirs,
                         rootDeviceID: Int32,
                         stopAt: Int32,
                         shouldContinue: @escaping () -> Bool,
                         completion: @escaping () -> Void) {
        let condition = NSCondition()
        var queue = initial
        var head = 0
        var busy = 0
        let group = DispatchGroup()

        func worker() {
            while true {
                condition.lock()
                while head >= queue.count && busy > 0 && shouldContinue() {
                    condition.wait()
                }
                if !shouldContinue() {
                    condition.broadcast()
                    condition.unlock()
                    return
                }
                if head >= queue.count && busy == 0 {
                    condition.broadcast()
                    condition.unlock()
                    return
                }
                let id = queue[head]
                head += 1
                if head > 8192 && head * 2 > queue.count {
                    queue.removeFirst(head)
                    head = 0
                }
                busy += 1
                condition.unlock()

                let subdirs = self.processDirectory(id, visited: visited, rootDeviceID: rootDeviceID,
                                                    stopAt: stopAt, shouldContinue: shouldContinue)

                condition.lock()
                queue.append(contentsOf: subdirs)
                busy -= 1
                condition.broadcast()
                condition.unlock()
            }
        }

        for _ in 0..<workerCount {
            group.enter()
            poolQueue.async {
                worker()
                group.leave()
            }
        }
        group.notify(queue: workQueue) { completion() }
    }

    private struct PendingChild {
        let name: String
        let isDirectory: Bool
        let scanned: Bool
        let size: Int64
        let mtime: Int64
    }

    private func processDirectory(_ id: Int32, visited: VisitedDirs, rootDeviceID: Int32,
                                  stopAt: Int32, shouldContinue: () -> Bool) -> [Int32] {
        if !shouldContinue() { return [] }

        treeLock.lock()
        guard let store = store else { treeLock.unlock(); return [] }
        let path = pathLocked(id)
        treeLock.unlock()

        let entries: [DirEntry]
        switch FastDirectoryScanner.list(atPath: path) {
        case .ok(let e):
            entries = e
        case .unsupported:
            entries = Self.fallbackList(URL(fileURLWithPath: path))
        case .denied:
            treeLock.lock()
            var n = store.node(id)
            n.flags |= TreeStore.flagInaccessible | TreeStore.flagScanned
            store.setNode(id, n)
            treeLock.unlock()
            completeSubtree(id, stopAt: stopAt)
            return []
        }

        var pending: [PendingChild] = []
        pending.reserveCapacity(entries.count)
        var claims: [(dev: Int32, ino: UInt64)] = []
        var pendingClaimIndex: [Int] = []
        pendingClaimIndex.reserveCapacity(entries.count)
        var fileBytes: Int64 = 0
        var fileCount = 0

        for entry in entries {
            if entry.isDirectory {
                if !crossMountPoints, rootDeviceID != 0,
                   entry.deviceID != 0, entry.deviceID != rootDeviceID {
                    continue
                }
                pending.append(PendingChild(name: entry.name, isDirectory: true,
                                            scanned: true, size: 0, mtime: entry.mtime))
                pendingClaimIndex.append(claims.count)
                claims.append((entry.deviceID, entry.inode))
            } else {
                pending.append(PendingChild(name: entry.name, isDirectory: false,
                                            scanned: true, size: entry.allocatedSize,
                                            mtime: entry.mtime))
                pendingClaimIndex.append(-1)
                fileBytes += entry.allocatedSize
                fileCount += 1
            }
        }
        let claimed = visited.claimAll(claims)
        for i in pending.indices where pendingClaimIndex[i] >= 0 {
            let isClaimed = claimed[pendingClaimIndex[i]]
            if !isClaimed {
                pending[i] = PendingChild(name: pending[i].name, isDirectory: true,
                                          scanned: true, size: 0, mtime: pending[i].mtime)
            } else {
                pending[i] = PendingChild(name: pending[i].name, isDirectory: true,
                                          scanned: false, size: 0, mtime: pending[i].mtime)
            }
        }

        var subdirs: [Int32] = []
        treeLock.lock()
        var parentNode = store.node(id)
        var first: Int32 = -1
        var last: Int32 = -1
        for child in pending {
            var flags: UInt8 = 0
            if child.isDirectory { flags |= TreeStore.flagDirectory }
            if child.scanned { flags |= TreeStore.flagScanned }
            let cid = store.allocateNode(name: child.name, parent: id, flags: flags,
                                         size: child.size, mtime: child.mtime)
            if first < 0 {
                first = cid
            } else {
                var ln = store.node(last)
                ln.nextSibling = cid
                store.setNode(last, ln)
            }
            last = cid
            if child.isDirectory && !child.scanned {
                subdirs.append(cid)
            }
        }
        parentNode.firstChild = first
        parentNode.pending = UInt32(subdirs.count)
        parentNode.size += fileBytes
        store.setNode(id, parentNode)
        treeLock.unlock()

        publishProgress(id: id, files: fileCount, bytes: fileBytes)

        if subdirs.isEmpty {
            completeSubtree(id, stopAt: stopAt)
        }
        return subdirs
    }

    private func completeSubtree(_ id: Int32, stopAt: Int32) {
        treeLock.lock()
        guard let store = store else { treeLock.unlock(); return }
        var current = id
        var cn = store.node(current)
        cn.flags |= TreeStore.flagScanned
        store.setNode(current, cn)
        while current != stopAt {
            let p = store.node(current).parent
            if p < 0 { break }
            var pn = store.node(p)
            pn.size += store.node(current).size
            if pn.pending > 0 { pn.pending -= 1 }
            if pn.pending == 0 {
                pn.flags |= TreeStore.flagScanned
                store.setNode(p, pn)
                current = p
            } else {
                store.setNode(p, pn)
                break
            }
        }
        treeLock.unlock()
    }

    // MARK: - Cache: apply + validate

    private func applyLoadedCache(_ cache: LoadedCache, target: URL) {
        treeLock.lock()
        saveEpoch += 1
        store = cache.store
        rootPath = target.standardizedFileURL.path
        treeIsFromCache = true
        refreshingNodes.removeAll()
        treeLock.unlock()

        cacheMeta = cache.meta
        rootID = 0
        scanTarget = target
        phase = .done
        capacityBytes = cache.meta.capacityBytes
        bytesScanned = cache.store.rootSize
        filesScanned = 0

        let live = readLiveCapacity(of: target)
        freeBytes = live.free
        if live.total > 0 { capacityBytes = live.total }
        let drift = abs(live.free - cache.meta.freeBytes)
        let threshold = max(Int64(500_000_000), (live.total > 0 ? live.total : cache.meta.capacityBytes) / 100)
        freshness = drift > threshold ? .stale(cache.meta.scanDate, driftBytes: drift)
                                      : .cached(cache.meta.scanDate)
        refreshTick &+= 1
    }

    func revalidateOnNavigate(_ id: Int32) {
        treeLock.lock()
        guard treeIsFromCache, let store, id >= 0, Int(id) < store.nodeCount else {
            treeLock.unlock()
            return
        }
        let n = store.node(id)
        guard n.flags & TreeStore.flagDirectory != 0,
              n.flags & TreeStore.flagInaccessible == 0,
              !refreshingNodes.contains(id),
              let target = scanTarget else {
            treeLock.unlock()
            return
        }
        let cachedMtime = n.mtime
        let path = pathLocked(id)
        let gen = generation
        treeLock.unlock()

        workQueue.async { [weak self] in
            guard let self else { return }
            guard let liveMtime = Self.directoryMtime(path), liveMtime != cachedMtime else { return }
            self.refreshSubtree(id, path: path, newMtime: liveMtime, generation: gen, target: target)
        }
    }

    private func refreshSubtree(_ id: Int32, path: String, newMtime: Int64, generation gen: Int, target: URL) {
        let identity = Self.identity(of: path)

        treeLock.lock()
        guard gen == generation, let store, !refreshingNodes.contains(id),
              id >= 0, Int(id) < store.nodeCount else {
            treeLock.unlock()
            return
        }
        refreshingNodes.insert(id)
        saveEpoch += 1
        var n = store.node(id)
        let oldSize = n.size
        _ = store.freeSubtree(id)
        n = store.node(id)
        n.firstChild = -1
        n.pending = 0
        n.size = 0
        n.mtime = newMtime
        n.flags &= ~TreeStore.flagScanned
        n.flags |= TreeStore.flagDirectory
        store.setNode(id, n)
        treeLock.unlock()

        runPool(initial: [id], visited: VisitedDirs(), rootDeviceID: identity.dev,
                stopAt: id,
                shouldContinue: { [weak self] in self?.isCurrent(gen) ?? false }) { [weak self] in
            guard let self else { return }
            self.treeLock.lock()
            let stillCurrent = gen == self.generation
            if stillCurrent, let store = self.store {
                let newSize = store.node(id).size
                var p = store.node(id).parent
                while p >= 0 {
                    var pn = store.node(p)
                    pn.size += (newSize - oldSize)
                    store.setNode(p, pn)
                    p = pn.parent
                }
            }
            self.refreshingNodes.remove(id)
            let shouldSave = stillCurrent && self.refreshingNodes.isEmpty
            self.treeLock.unlock()
            guard stillCurrent else { return }
            DispatchQueue.main.async { self.refreshTick &+= 1 }
            if shouldSave { self.scheduleCacheSave(target: target) }
        }
    }

    // MARK: - Cache: save

    private func saveCache(target: URL, capacity: Int64, free: Int64) {
        cacheMeta = CacheMeta(targetPath: target.standardizedFileURL.path,
                              scanDate: Date(), capacityBytes: capacity, freeBytes: free)
        let meta = cacheMeta!
        treeLock.lock()
        let store = self.store
        let epoch = saveEpoch
        treeLock.unlock()
        guard let store else { return }
        workQueue.async {
            DiskCache.save(store: store, meta: meta, cancelled: { [weak self] in
                guard let self else { return true }
                self.treeLock.lock()
                defer { self.treeLock.unlock() }
                return self.saveEpoch != epoch
            })
        }
    }

    private func scheduleCacheSave(target: URL) {
        saveWorkItem?.cancel()
        let scanDate = cacheMeta?.scanDate ?? Date()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.treeLock.lock()
            let store = self.store
            let epoch = self.saveEpoch
            self.treeLock.unlock()
            guard let store else { return }
            let capacity = self.readLiveCapacity(of: target)
            let meta = CacheMeta(targetPath: target.standardizedFileURL.path,
                                 scanDate: scanDate,
                                 capacityBytes: capacity.total, freeBytes: capacity.free)
            DiskCache.save(store: store, meta: meta, cancelled: { [weak self] in
                guard let self else { return true }
                self.treeLock.lock()
                defer { self.treeLock.unlock() }
                return self.saveEpoch != epoch
            })
        }
        saveWorkItem = item
        workQueue.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    // MARK: - Generation / cancellation

    private func beginGeneration() -> Int {
        treeLock.lock()
        generation += 1
        saveEpoch += 1
        cancelRequested = false
        let gen = generation
        treeLock.unlock()
        return gen
    }

    private func isCurrent(_ gen: Int) -> Bool {
        treeLock.lock()
        defer { treeLock.unlock() }
        return gen == generation && !cancelRequested
    }

    private func wasCancelled() -> Bool {
        treeLock.lock()
        defer { treeLock.unlock() }
        return cancelRequested
    }

    // MARK: - Progress

    private func resetProgress() {
        filesScanned = 0
        bytesScanned = 0
        currentPath = ""
        treeLock.lock()
        bgFiles = 0
        bgBytes = 0
        bgPath = ""
        lastFlush = .distantPast
        treeLock.unlock()
    }

    private func publishProgress(id: Int32, files: Int, bytes: Int64) {
        treeLock.lock()
        bgFiles += files
        bgBytes += bytes
        let now = Date()
        let due = now.timeIntervalSince(lastFlush) > 0.08
        if due {
            lastFlush = now
            bgPath = pathLocked(id)
        }
        let f = bgFiles, b = bgBytes, p = bgPath
        treeLock.unlock()

        guard due else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.filesScanned = f
            self.bytesScanned = b
            self.currentPath = p
            self.refreshTick &+= 1
        }
    }

    private func progressSnapshot() -> (Int, Int64) {
        treeLock.lock()
        defer { treeLock.unlock() }
        return (bgFiles, bgBytes)
    }

    // MARK: - Capacity helpers

    private func readCapacity(of url: URL) {
        let cap = readLiveCapacity(of: url)
        capacityBytes = cap.total
        freeBytes = cap.free
    }

    private func readLiveCapacity(of url: URL) -> (total: Int64, free: Int64) {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ]
        guard let rv = try? url.resourceValues(forKeys: keys) else { return (0, 0) }
        let total = Int64(rv.volumeTotalCapacity ?? 0)
        let free = rv.volumeAvailableCapacityForImportantUsage ?? Int64(rv.volumeAvailableCapacity ?? 0)
        return (total, free)
    }

    // MARK: - Volume + mtime helpers

    static func directoryMtime(_ path: String) -> Int64? {
        var st = stat()
        return path.withCString { lstat($0, &st) == 0 ? Int64(st.st_mtimespec.tv_sec) : nil }
    }

    static func identity(of path: String) -> (dev: Int32, ino: UInt64, mtime: Int64) {
        var st = stat()
        guard path.withCString({ lstat($0, &st) == 0 }) else { return (0, 0, 0) }
        return (Int32(truncatingIfNeeded: st.st_dev), UInt64(st.st_ino), Int64(st.st_mtimespec.tv_sec))
    }

    // MARK: - Tree edit (after trashing)

    func removeFromTree(_ id: Int32) {
        treeLock.lock()
        if let store, id > 0, Int(id) < store.nodeCount {
            let n = store.node(id)
            let p = n.parent
            if p >= 0 {
                var pn = store.node(p)
                if pn.firstChild == id {
                    pn.firstChild = n.nextSibling
                    store.setNode(p, pn)
                } else {
                    var prev = pn.firstChild
                    while prev >= 0 {
                        var prevN = store.node(prev)
                        if prevN.nextSibling == id {
                            prevN.nextSibling = n.nextSibling
                            store.setNode(prev, prevN)
                            break
                        }
                        prev = prevN.nextSibling
                    }
                }
                let removedSize = n.size
                var a = p
                while a >= 0 {
                    var an = store.node(a)
                    an.size -= removedSize
                    store.setNode(a, an)
                    a = an.parent
                }
            }
            _ = store.freeSubtree(id)
            saveEpoch += 1
        }
        treeLock.unlock()
        refreshTick &+= 1
        if let target = scanTarget {
            scheduleCacheSave(target: target)
        }
    }

    // MARK: - Fallback enumeration

    private static func fallbackList(_ url: URL) -> [DirEntry] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .nameKey,
                                         .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
                                         .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: Array(keys), options: []) else { return [] }
        return urls.map { child in
            let rv = try? child.resourceValues(forKeys: keys)
            let isSymlink = rv?.isSymbolicLink ?? false
            let isDir = (rv?.isDirectory ?? false) && !isSymlink
            let size = Int64(rv?.totalFileAllocatedSize ?? rv?.fileAllocatedSize ?? rv?.fileSize ?? 0)
            let mtime = Int64(rv?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            return DirEntry(name: rv?.name ?? child.lastPathComponent,
                            isDirectory: isDir, isSymlink: isSymlink,
                            allocatedSize: isDir ? 0 : size, mtime: mtime,
                            deviceID: 0, inode: 0)
        }
    }
}
