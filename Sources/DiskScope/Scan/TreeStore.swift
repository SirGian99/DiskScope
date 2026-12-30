import Foundation

struct NodeRow: Identifiable {
    let id: Int32
    let name: String
    let size: Int64
    let isDirectory: Bool
    let inaccessible: Bool
    let scanned: Bool
    let listed: Bool
    let calculating: Bool
}

final class TreeStore {
    struct Node {
        var size: Int64
        var mtime: Int64
        var parent: Int32
        var firstChild: Int32
        var nextSibling: Int32
        var nameOffset: UInt32
        var pending: UInt32
        var nameLen: UInt16
        var flags: UInt8
        var reserved: UInt8
    }

    static let flagDirectory: UInt8 = 1
    static let flagScanned: UInt8 = 2
    static let flagInaccessible: UInt8 = 4
    static let flagListed: UInt8 = 8

    static let nodeStride = MemoryLayout<Node>.stride

    private(set) var nodeCount: Int = 0
    private(set) var nameCount: Int = 0

    private var nodes: UnsafeMutablePointer<Node>?
    private var nodeCapacity = 0
    private var names: UnsafeMutablePointer<UInt8>?
    private var nameCapacity = 0
    private var freeNodes: [Int32] = []

    init() {
        precondition(Self.nodeStride == 40)
        nodeCapacity = 64
        nodes = UnsafeMutablePointer<Node>.allocate(capacity: nodeCapacity)
        nameCapacity = 1024
        names = UnsafeMutablePointer<UInt8>.allocate(capacity: nameCapacity)
    }

    deinit {
        nodes?.deallocate()
        names?.deallocate()
    }

    var rootSize: Int64 { node(0).size }

    func node(_ id: Int32) -> Node {
        nodes!.advanced(by: Int(id)).pointee
    }

    func setNode(_ id: Int32, _ value: Node) {
        nodes!.advanced(by: Int(id)).pointee = value
    }

    func name(_ id: Int32) -> String {
        let n = node(id)
        let start = names!.advanced(by: Int(n.nameOffset))
        return String(decoding: UnsafeBufferPointer(start: start, count: Int(n.nameLen)), as: UTF8.self)
    }

    func isDirectory(_ id: Int32) -> Bool {
        node(id).flags & Self.flagDirectory != 0
    }

    func isInaccessible(_ id: Int32) -> Bool {
        node(id).flags & Self.flagInaccessible != 0
    }

    private func ensureNodeCapacity(_ needed: Int) {
        guard needed > nodeCapacity else { return }
        var cap = max(nodeCapacity, 64)
        while cap < needed { cap += cap / 2 + 16 }
        let p = UnsafeMutablePointer<Node>.allocate(capacity: cap)
        p.initialize(from: nodes!, count: nodeCount)
        nodes!.deallocate()
        nodes = p
        nodeCapacity = cap
    }

    private func ensureNameCapacity(_ needed: Int) {
        guard needed > nameCapacity else { return }
        var cap = max(nameCapacity, 1024)
        while cap < needed { cap += cap / 2 + 256 }
        let p = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
        if nameCount > 0 {
            p.initialize(from: names!, count: nameCount)
        }
        names!.deallocate()
        names = p
        nameCapacity = cap
    }

    private func appendName(_ name: String, byteCount: Int) -> UInt32 {
        ensureNameCapacity(nameCount + byteCount)
        let offset = UInt32(nameCount)
        var i = nameCount
        var written = 0
        for b in name.utf8 {
            if written >= byteCount { break }
            names!.advanced(by: i).pointee = b
            i += 1
            written += 1
        }
        nameCount = i
        return offset
    }

    private func writeName(_ name: String, at offset: UInt32, byteCount: Int) {
        var i = Int(offset)
        var written = 0
        for b in name.utf8 {
            if written >= byteCount { break }
            names!.advanced(by: i).pointee = b
            i += 1
            written += 1
        }
    }

    func allocateNode(name: String, parent: Int32, flags: UInt8, size: Int64, mtime: Int64) -> Int32 {
        let byteCount = min(name.utf8.count, Int(UInt16.max))
        let id: Int32
        let offset: UInt32
        if let reused = freeNodes.popLast() {
            id = reused
            let old = node(reused)
            if Int(old.nameLen) >= byteCount {
                offset = old.nameOffset
                writeName(name, at: offset, byteCount: byteCount)
            } else {
                offset = appendName(name, byteCount: byteCount)
            }
        } else {
            id = Int32(nodeCount)
            ensureNodeCapacity(nodeCount + 1)
            nodeCount += 1
            offset = appendName(name, byteCount: byteCount)
        }
        setNode(id, Node(size: size, mtime: mtime, parent: parent, firstChild: -1,
                         nextSibling: -1, nameOffset: offset, pending: 0,
                         nameLen: UInt16(byteCount), flags: flags, reserved: 0))
        return id
    }

    func freeSubtree(_ root: Int32) -> [Int32] {
        var freed: [Int32] = []
        var stack: [Int32] = []
        var child = node(root).firstChild
        while child >= 0 {
            stack.append(child)
            child = node(child).nextSibling
        }
        while let id = stack.popLast() {
            freed.append(id)
            var c = node(id).firstChild
            while c >= 0 {
                stack.append(c)
                c = node(c).nextSibling
            }
            freeNodes.append(id)
        }
        return freed
    }

    func shrink() {
        if nodeCount > 0 && nodeCapacity > nodeCount {
            if let p = realloc(nodes, nodeCount * Self.nodeStride) {
                nodes = p.assumingMemoryBound(to: Node.self)
                nodeCapacity = nodeCount
            }
        }
        if nameCount > 0 && nameCapacity > nameCount {
            if let p = realloc(names, nameCount) {
                names = p.assumingMemoryBound(to: UInt8.self)
                nameCapacity = nameCount
            }
        }
    }

    func adopt(nodes: UnsafeMutablePointer<Node>, nodeCount: Int,
               names: UnsafeMutablePointer<UInt8>, nameCount: Int) {
        self.nodes?.deallocate()
        self.names?.deallocate()
        self.nodes = nodes
        self.nodeCapacity = nodeCount
        self.nodeCount = nodeCount
        self.names = names
        self.nameCapacity = nameCount
        self.nameCount = nameCount
    }

    func withRawBuffers(_ body: (UnsafePointer<Node>, Int, UnsafePointer<UInt8>, Int) throws -> Void) rethrows {
        try body(UnsafePointer(nodes!), nodeCount, UnsafePointer(names!), nameCount)
    }
}
