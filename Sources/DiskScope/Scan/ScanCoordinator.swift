import Foundation
import SwiftUI

private struct DirKey: Hashable {
    let dev: Int32
    let ino: UInt64
}

private final class VisitedDirs {
    private let lock = NSLock()
    private var set: Set<DirKey>

    init(_ initial: [DirKey] = []) {
        set = Set(initial)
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

private final class ScanPool {
    private let condition = NSCondition()
    private let queue = DispatchQueue(label: "io.diskscope.pool", qos: .userInitiated, attributes: .concurrent)
    private let workerCount: Int
    private let process: (Int32) -> [Int32]
    private let onIdle: () -> Void
    private var priorityStack: [Int32] = []
    private var normalStack: [Int32] = []
    private var busy = 0
    private var workers = 0
    private var stopped = false
    private var idleReported = true

    init(workerCount: Int, process: @escaping (Int32) -> [Int32], onIdle: @escaping () -> Void) {
        self.workerCount = workerCount
        self.process = process
        self.onIdle = onIdle
    }

    var isIdle: Bool {
        condition.lock()
        defer { condition.unlock() }
        return priorityStack.isEmpty && normalStack.isEmpty && busy == 0 && workers == 0
    }

    func push(_ ids: [Int32], priority: Bool) {
        guard !ids.isEmpty else { return }
        condition.lock()
        guard !stopped else { condition.unlock(); return }
        if priority {
            priorityStack.append(contentsOf: ids)
        } else {
            normalStack.append(contentsOf: ids)
        }
        idleReported = false
        if workers == 0 {
            for _ in 0..<workerCount {
                workers += 1
                queue.async { [weak self] in self?.workerLoop() }
            }
        }
        condition.broadcast()
        condition.unlock()
    }

    func promote(_ ids: [Int32]) {
        guard !ids.isEmpty else { return }
        condition.lock()
        guard !stopped else { condition.unlock(); return }
        let idSet = Set(ids)
        priorityStack.removeAll { idSet.contains($0) }
        normalStack.removeAll { idSet.contains($0) }
        priorityStack.append(contentsOf: ids)
        idleReported = false
        if workers == 0 {
            for _ in 0..<workerCount {
                workers += 1
                queue.async { [weak self] in self?.workerLoop() }
            }
        }
        condition.broadcast()
        condition.unlock()
    }

    func stop() {
        condition.lock()
        stopped = true
        priorityStack.removeAll()
        normalStack.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    private func workerLoop() {
        while true {
            condition.lock()
            while !stopped && priorityStack.isEmpty && normalStack.isEmpty && busy > 0 {
                condition.wait()
            }
            if stopped {
                workers -= 1
                condition.broadcast()
                condition.unlock()
                return
            }
            let priority: Bool
            let id: Int32
            if let p = priorityStack.popLast() {
                id = p
                priority = true
            } else if let n = normalStack.popLast() {
                id = n
                priority = false
            } else {
                workers -= 1
                var notify = false
                if workers == 0 && !idleReported {
                    idleReported = true
                    notify = true
                }
                condition.broadcast()
                condition.unlock()
                if notify { onIdle() }
                return
            }
            busy += 1
            condition.unlock()

            let subdirs = process(id)

            condition.lock()
            if !stopped {
                if priority {
                    priorityStack.append(contentsOf: subdirs)
                } else {
                    normalStack.append(contentsOf: subdirs)
                }
            }
            busy -= 1
            condition.broadcast()
            condition.unlock()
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
    private let workerCount = max(4, min(16, ProcessInfo.processInfo.activeProcessorCount))

    private var store: TreeStore?
    private var rootPath = "/"
    private var rootDeviceID: Int32 = 0
    private var visited = VisitedDirs()
    private var pool: ScanPool?
    private var poolGeneration = 0
    private var queuedDirs = Set<Int32>()
    private var priorityRequested = Set<Int32>()
    private var focusRequested = Set<Int32>()
    private var processingDirs = Set<Int32>()

    private var generation = 0
    private var cancelRequested = false
    private var bgFiles = 0
    private var bgBytes: Int64 = 0
    private var bgPath = ""
    private var lastFlush = Date.distantPast

    private var treeIsFromCache = false
    private var cacheMeta: CacheMeta?
    private var cacheDirty = false
    private var saveEpoch = 0
    private var saveWorkItem: DispatchWorkItem?

    // MARK: - Reading

    func sortedChildren(of id: Int32) -> [NodeRow] {
        var rows: [NodeRow] = []
        var toEnqueue: [Int32] = []
        treeLock.lock()
        guard let store, id >= 0, Int(id) < store.nodeCount else {
            treeLock.unlock()
            return []
        }
        let parent = store.node(id)
        let parentIsDir = parent.flags & TreeStore.flagDirectory != 0
        let parentScanned = parent.flags & TreeStore.flagScanned != 0
        var needsFocus = false
        if parentIsDir && parent.flags & TreeStore.flagInaccessible == 0 {
            if parent.flags & TreeStore.flagListed == 0 {
                needsFocus = true
            } else if !parentScanned {
                var c = parent.firstChild
                while c >= 0 {
                    let cn = store.node(c)
                    if cn.flags & TreeStore.flagDirectory != 0, cn.flags & TreeStore.flagScanned == 0 {
                        if cn.flags & TreeStore.flagListed == 0 {
                            toEnqueue.append(c)
                        } else {
                            var g = cn.firstChild
                            while g >= 0 {
                                let gn = store.node(g)
                                if gn.flags & TreeStore.flagDirectory != 0,
                                   gn.flags & TreeStore.flagScanned == 0,
                                   gn.flags & TreeStore.flagListed == 0 {
                                    toEnqueue.append(g)
                                }
                                g = gn.nextSibling
                            }
                        }
                    }
                    c = cn.nextSibling
                }
            }
        }
        var child = parent.firstChild
        while child >= 0 {
            let n = store.node(child)
            let isDir = n.flags & TreeStore.flagDirectory != 0
            rows.append(NodeRow(id: child,
                                name: store.name(child),
                                size: n.size,
                                isDirectory: isDir,
                                inaccessible: n.flags & TreeStore.flagInaccessible != 0,
                                scanned: n.flags & TreeStore.flagScanned != 0,
                                listed: n.flags & TreeStore.flagListed != 0,
                                calculating: isDir && n.flags & TreeStore.flagScanned == 0))
            child = n.nextSibling
        }
        treeLock.unlock()
        if needsFocus { focusEnqueue(id) }
        if !toEnqueue.isEmpty { enqueue(toEnqueue, priority: true) }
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
        let isDir = n.flags & TreeStore.flagDirectory != 0
        return NodeRow(id: id,
                       name: store.name(id),
                       size: n.size,
                       isDirectory: isDir,
                       inaccessible: n.flags & TreeStore.flagInaccessible != 0,
                       scanned: n.flags & TreeStore.flagScanned != 0,
                       listed: n.flags & TreeStore.flagListed != 0,
                       calculating: isDir && n.flags & TreeStore.flagScanned == 0)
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
        let p = pool
        pool = nil
        queuedDirs.removeAll()
        priorityRequested.removeAll()
        focusRequested.removeAll()
        treeLock.unlock()
        p?.stop()
        phase = .cancelled
    }

    // MARK: - Full / lazy scan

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
        let oldPool = pool
        pool = nil
        processingDirs.removeAll()
        queuedDirs.removeAll()
        priorityRequested.removeAll()
        focusRequested.removeAll()
        store = newStore
        rootPath = target.standardizedFileURL.path
        rootDeviceID = identity.dev
        visited = VisitedDirs(identity.ino != 0 ? [DirKey(dev: identity.dev, ino: identity.ino)] : [])
        treeIsFromCache = false
        cacheDirty = false
        treeLock.unlock()
        oldPool?.stop()

        self.rootID = rootID
        scanTarget = target
        phase = .scanning
        freshness = .live
        resetProgress()
        readCapacity(of: target)

        enqueue([rootID], priority: false)
    }

    // MARK: - Work scheduling

    private func enqueue(_ ids: [Int32], priority: Bool) {
        var toPush: [Int32] = []
        var targetPool: ScanPool?
        var gen = 0
        treeLock.lock()
        if let store {
            for id in ids {
                guard id >= 0, Int(id) < store.nodeCount else { continue }
                let n = store.node(id)
                guard n.flags & TreeStore.flagDirectory != 0,
                      n.flags & TreeStore.flagListed == 0,
                      n.flags & TreeStore.flagInaccessible == 0,
                      !processingDirs.contains(id) else { continue }
                if priority {
                    guard !priorityRequested.contains(id) else { continue }
                    priorityRequested.insert(id)
                } else {
                    guard !queuedDirs.contains(id) else { continue }
                    queuedDirs.insert(id)
                }
                toPush.append(id)
            }
            if !toPush.isEmpty {
                if cancelRequested { cancelRequested = false }
                saveEpoch += 1
                gen = generation
                if let existing = pool, poolGeneration == gen {
                    targetPool = existing
                } else {
                    let p = ScanPool(workerCount: workerCount,
                                     process: { [weak self] id in self?.processDirectory(id) ?? [] },
                                     onIdle: { [weak self] in self?.poolDidIdle(gen) })
                    pool = p
                    poolGeneration = gen
                    targetPool = p
                }
            }
        }
        treeLock.unlock()
        guard let targetPool, !toPush.isEmpty else { return }
        targetPool.push(toPush, priority: priority)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            if self.phase != .scanning { self.phase = .scanning }
        }
    }

    private func focusEnqueue(_ id: Int32) {
        var targetPool: ScanPool?
        var gen = 0
        var shouldPromote = false
        treeLock.lock()
        if let store, id >= 0, Int(id) < store.nodeCount {
            let n = store.node(id)
            if n.flags & TreeStore.flagDirectory != 0,
               n.flags & TreeStore.flagListed == 0,
               n.flags & TreeStore.flagInaccessible == 0,
               !processingDirs.contains(id),
               !focusRequested.contains(id) {
                focusRequested.insert(id)
                if cancelRequested { cancelRequested = false }
                saveEpoch += 1
                gen = generation
                if let existing = pool, poolGeneration == gen {
                    targetPool = existing
                } else {
                    let p = ScanPool(workerCount: workerCount,
                                     process: { [weak self] id in self?.processDirectory(id) ?? [] },
                                     onIdle: { [weak self] in self?.poolDidIdle(gen) })
                    pool = p
                    poolGeneration = gen
                    targetPool = p
                }
                shouldPromote = true
            }
        }
        treeLock.unlock()
        guard shouldPromote, let targetPool else { return }
        targetPool.promote([id])
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            if self.phase != .scanning { self.phase = .scanning }
        }
    }

    private func poolDidIdle(_ gen: Int) {
        treeLock.lock()
        guard gen == generation, let store, let currentPool = pool, currentPool.isIdle else {
            treeLock.unlock()
            return
        }
        let cancelled = cancelRequested
        let rootScanned = store.nodeCount > 0 && store.node(0).flags & TreeStore.flagScanned != 0
        let fromCache = treeIsFromCache
        let dirty = cacheDirty
        cacheDirty = false
        if rootScanned && !cancelled { store.shrink() }
        let (f, b) = (bgFiles, bgBytes)
        treeLock.unlock()
        guard !cancelled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isCurrent(gen) else { return }
            self.treeLock.lock()
            let stillIdle = self.generation == gen && !self.cancelRequested && (self.pool?.isIdle ?? false)
            self.treeLock.unlock()
            guard stillIdle else { return }
            self.filesScanned = f
            self.bytesScanned = b
            self.phase = .done
            self.refreshTick &+= 1
            guard rootScanned else { return }
            if fromCache {
                if dirty, let target = self.scanTarget { self.scheduleCacheSave(target: target) }
            } else if let target = self.scanTarget {
                let capacity = self.readLiveCapacity(of: target)
                self.freshness = .live
                self.saveCache(target: target, capacity: capacity.total, free: capacity.free)
            }
        }
    }

    // MARK: - Directory processing

    private struct PendingChild {
        let name: String
        let isDirectory: Bool
        let scanned: Bool
        let size: Int64
        let mtime: Int64
    }

    private func processDirectory(_ id: Int32) -> [Int32] {
        treeLock.lock()
        queuedDirs.remove(id)
        priorityRequested.remove(id)
        focusRequested.remove(id)
        guard let store = store, id >= 0, Int(id) < store.nodeCount else {
            treeLock.unlock()
            return []
        }
        var node = store.node(id)
        if node.flags & TreeStore.flagDirectory == 0
            || node.flags & TreeStore.flagListed != 0
            || processingDirs.contains(id)
            || (node.parent < 0 && id != 0) {
            treeLock.unlock()
            return []
        }
        processingDirs.insert(id)
        let path = pathLocked(id)
        let device = rootDeviceID
        treeLock.unlock()

        let entries: [DirEntry]
        switch FastDirectoryScanner.list(atPath: path) {
        case .ok(let e):
            entries = e
        case .unsupported:
            entries = Self.fallbackList(URL(fileURLWithPath: path))
        case .denied:
            treeLock.lock()
            processingDirs.remove(id)
            if let store = self.store, id >= 0, Int(id) < store.nodeCount {
                var nn = store.node(id)
                nn.flags |= TreeStore.flagInaccessible | TreeStore.flagScanned | TreeStore.flagListed
                store.setNode(id, nn)
            }
            treeLock.unlock()
            completeSubtree(id)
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
                if !crossMountPoints, device != 0,
                   entry.deviceID != 0, entry.deviceID != device {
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
            pending[i] = PendingChild(name: pending[i].name, isDirectory: true,
                                      scanned: !isClaimed, size: 0, mtime: pending[i].mtime)
        }

        var subdirs: [Int32] = []
        treeLock.lock()
        processingDirs.remove(id)
        guard let store2 = self.store, id >= 0, Int(id) < store2.nodeCount else {
            treeLock.unlock()
            return []
        }
        var parentNode = store2.node(id)
        let orphaned = parentNode.parent < 0 && id != 0
        var first: Int32 = -1
        var last: Int32 = -1
        for child in pending {
            var flags: UInt8 = 0
            if child.isDirectory { flags |= TreeStore.flagDirectory }
            if child.scanned { flags |= TreeStore.flagScanned }
            let cid = store2.allocateNode(name: child.name, parent: id, flags: flags,
                                          size: child.size, mtime: child.mtime)
            if first < 0 {
                first = cid
            } else {
                var ln = store2.node(last)
                ln.nextSibling = cid
                store2.setNode(last, ln)
            }
            last = cid
            if child.isDirectory && !child.scanned {
                subdirs.append(cid)
            }
        }
        parentNode.firstChild = first
        parentNode.pending = UInt32(subdirs.count)
        parentNode.flags |= TreeStore.flagListed
        store2.setNode(id, parentNode)
        addSizeLocked(store2, id, fileBytes)
        treeLock.unlock()

        publishProgress(id: id, files: fileCount, bytes: fileBytes)

        if orphaned { return [] }
        if subdirs.isEmpty {
            completeSubtree(id)
        }
        return subdirs
    }

    private func addSizeLocked(_ store: TreeStore, _ id: Int32, _ delta: Int64) {
        guard delta != 0 else { return }
        var cur = id
        while cur >= 0 {
            var n = store.node(cur)
            n.size += delta
            store.setNode(cur, n)
            cur = n.parent
        }
    }

    private func completeSubtree(_ id: Int32) {
        treeLock.lock()
        guard let store = store, id >= 0, Int(id) < store.nodeCount else {
            treeLock.unlock()
            return
        }
        var current = id
        var cn = store.node(current)
        cn.flags |= TreeStore.flagScanned
        store.setNode(current, cn)
        while true {
            let p = store.node(current).parent
            if p < 0 { break }
            var pn = store.node(p)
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
        let identity = Self.identity(of: target.path)
        treeLock.lock()
        saveEpoch += 1
        let oldPool = pool
        pool = nil
        processingDirs.removeAll()
        queuedDirs.removeAll()
        priorityRequested.removeAll()
        focusRequested.removeAll()
        store = cache.store
        rootPath = target.standardizedFileURL.path
        rootDeviceID = identity.dev
        visited = VisitedDirs(identity.ino != 0 ? [DirKey(dev: identity.dev, ino: identity.ino)] : [])
        treeIsFromCache = true
        cacheDirty = false
        treeLock.unlock()
        oldPool?.stop()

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
              n.flags & TreeStore.flagScanned != 0,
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
            self.refreshSubtree(id, path: path, newMtime: liveMtime, gen: gen, target: target)
        }
    }

    private func refreshSubtree(_ id: Int32, path: String, newMtime: Int64, gen: Int, target: URL) {
        let identity = Self.identity(of: path)
        treeLock.lock()
        guard gen == generation, let store, id >= 0, Int(id) < store.nodeCount else {
            treeLock.unlock()
            return
        }
        var n = store.node(id)
        guard n.flags & TreeStore.flagScanned != 0 else {
            treeLock.unlock()
            return
        }
        let oldSize = n.size
        var p = n.parent
        while p >= 0 {
            var pn = store.node(p)
            pn.size -= oldSize
            store.setNode(p, pn)
            p = pn.parent
        }
        _ = store.freeSubtree(id)
        n = store.node(id)
        n.firstChild = -1
        n.pending = 0
        n.size = 0
        n.mtime = newMtime
        n.flags &= ~(TreeStore.flagScanned | TreeStore.flagListed | TreeStore.flagInaccessible)
        n.flags |= TreeStore.flagDirectory
        store.setNode(id, n)
        if rootDeviceID == 0 { rootDeviceID = identity.dev }
        visited = VisitedDirs(identity.ino != 0 ? [DirKey(dev: identity.dev, ino: identity.ino)] : [])
        cacheDirty = true
        saveEpoch += 1
        treeLock.unlock()
        enqueue([id], priority: true)
        DispatchQueue.main.async { [weak self] in self?.refreshTick &+= 1 }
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
        var shouldSave = false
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
                var fixPending = true
                while a >= 0 {
                    var an = store.node(a)
                    an.size -= removedSize
                    if fixPending {
                        if an.pending > 0 { an.pending -= 1 }
                        if an.pending == 0 {
                            an.flags |= TreeStore.flagScanned
                        } else {
                            fixPending = false
                        }
                    }
                    store.setNode(a, an)
                    a = an.parent
                }
            }
            var orphan = store.node(id)
            orphan.parent = -1
            orphan.nextSibling = -1
            store.setNode(id, orphan)
            cacheDirty = true
            saveEpoch += 1
            shouldSave = store.node(0).flags & TreeStore.flagScanned != 0
        }
        treeLock.unlock()
        refreshTick &+= 1
        if shouldSave, let target = scanTarget {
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
