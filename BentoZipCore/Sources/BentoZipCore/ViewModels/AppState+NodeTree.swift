import Foundation

extension AppState {

    // MARK: - Single-Source-of-Truth Tree Primitives

    public func node(for id: UUID) -> FileNode? { nodesByID[id] }

    func replaceRootNodes(_ nodes: [FileNode]) {
        rootNodes = nodes
        nodesByID.removeAll(keepingCapacity: true)
        excludedCompressRelativePaths.removeAll(keepingCapacity: true)
        excludedCompressStandardizedPaths.removeAll(keepingCapacity: true)
        registerSubtrees(nodes)
        navigationNodeIDs.removeAll { nodesByID[$0] == nil }
        selectedEntryIDs = selectedEntryIDs.filter { nodesByID[$0] != nil }
        recomputeEntryMetrics()
        bumpTreeStructureRevision()
    }

    func appendRootNodes(_ newNodes: [FileNode]) {
        rootNodes = Self.sortedNodes(rootNodes + newNodes)
        registerSubtrees(newNodes)
        recomputeEntryMetrics()
        bumpTreeStructureRevision()
    }

    func updateNodeSize(id: UUID, bytes: Int64) {
        guard let node = nodesByID[id] else { return }
        let delta = bytes - node.size
        node.size = bytes
        if !node.isFromArchive && node.parent == nil { totalSize += delta }
        recordNodeUpdate(id: id, reloadChildren: false)
    }

    func attachLoadedChildren(_ children: [FileNode], to id: UUID, recordUpdate: Bool = true) {
        guard let node = nodesByID[id] else { return }
        node.children?.forEach(unregisterSubtree)
        children.forEach { $0.parent = node }
        node.children = children
        node.hasLoadedChildren = true
        registerSubtrees(children)
        if recordUpdate { recordNodeUpdate(id: id, reloadChildren: true) }
    }

    /// Removes top-level staged items or nested items inside staged local folders.
    /// Returns any root directories whose sizes should be recomputed after nested directory removal.
    @discardableResult
    func removeNodesInTree(matching ids: Set<UUID>) -> [(id: UUID, url: URL)] {
        guard !ids.isEmpty else { return [] }

        // Skip descendants whose ancestor is already targeted for removal.
        let effectiveIDs = Set(ids.filter { id in
            guard let node = nodesByID[id] else { return false }
            var ancestor = node.parent
            while let current = ancestor {
                if ids.contains(current.id) { return false }
                ancestor = current.parent
            }
            return true
        })
        guard !effectiveIDs.isEmpty else { return [] }

        var removedRoot = false
        var updatedParentIDs: [UUID] = []
        var updatedParentSet: Set<UUID> = []
        var rootsNeedingResizing: [UUID: URL] = [:]

        // 1. Remove matching root nodes
        var removedRootPrefixes: [(relPrefix: String, pathPrefix: String)] = []
        rootNodes.removeAll { node in
            guard effectiveIDs.contains(node.id) else { return false }
            let rootName = node.url.lastPathComponent
            let rootPath = node.url.standardizedFileURL.path
            removedRootPrefixes.append((rootName + "/", rootPath + "/"))
            unregisterSubtree(node)
            removedRoot = true
            return true
        }

        if !removedRootPrefixes.isEmpty {
            excludedCompressRelativePaths = excludedCompressRelativePaths.filter { rel in
                !removedRootPrefixes.contains { rel.hasPrefix($0.relPrefix) }
            }
            excludedCompressStandardizedPaths = excludedCompressStandardizedPaths.filter { path in
                !removedRootPrefixes.contains { path.hasPrefix($0.pathPrefix) }
            }
        }

        // 2. Remove matching nested nodes from their parent and record compress exclusions
        for id in effectiveIDs {
            guard let node = nodesByID[id], let parent = node.parent else { continue }
            var rootAncestor = parent
            while let next = rootAncestor.parent {
                rootAncestor = next
            }

            if !node.isFromArchive {
                let standardizedNodePath = node.url.standardizedFileURL.path
                excludedCompressStandardizedPaths.insert(standardizedNodePath)
                if let archiveRelPath = Self.compressArchiveRelativePath(for: node, under: rootAncestor) {
                    excludedCompressRelativePaths.insert(archiveRelPath)
                }

                if node.size > 0 {
                    let newRootSize = max(0, rootAncestor.size - node.size)
                    let delta = newRootSize - rootAncestor.size
                    rootAncestor.size = newRootSize
                    totalSize = max(0, totalSize + delta)
                    if !removedRoot {
                        recordNodeUpdate(id: rootAncestor.id, reloadChildren: false)
                    }
                } else if node.isDirectory {
                    rootsNeedingResizing[rootAncestor.id] = rootAncestor.url
                }
            }

            parent.children?.removeAll { $0.id == node.id }
            unregisterSubtree(node)
            if updatedParentSet.insert(parent.id).inserted {
                updatedParentIDs.append(parent.id)
            }
        }

        guard removedRoot || !updatedParentIDs.isEmpty else { return [] }

        let oldNavCount = navigationNodeIDs.count
        navigationNodeIDs.removeAll { nodesByID[$0] == nil }
        let navigationChanged = navigationNodeIDs.count != oldNavCount
        selectedEntryIDs = selectedEntryIDs.filter { nodesByID[$0] != nil }

        if removedRoot || navigationChanged {
            recomputeEntryMetrics()
            bumpTreeStructureRevision()
        } else {
            for parentID in updatedParentIDs {
                recordNodeUpdate(id: parentID, reloadChildren: true)
            }
        }

        return rootsNeedingResizing.map { (id: $0.key, url: $0.value) }
    }

    private static func compressArchiveRelativePath(for node: FileNode, under root: FileNode) -> String? {
        let rootPath = root.url.standardizedFileURL.path
        let nodePath = node.url.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard nodePath.hasPrefix(prefix) else { return nil }
        let suffix = String(nodePath.dropFirst(prefix.count))
        guard !suffix.isEmpty else { return nil }
        let rootName = root.url.lastPathComponent
        return rootName.isEmpty ? suffix : "\(rootName)/\(suffix)"
    }

    func resolveOrRegisterNode(_ node: FileNode) -> FileNode {
        if let existing = nodesByID[node.id] { return existing }
        registerSubtrees([node])
        return node
    }

    // MARK: - Incremental Node Update Log

    /// Returns all incremental node updates after `revision`, or `nil` if the buffer overflowed
    /// (in which case the caller should fall back to `reloadData()`).
    public func nodeUpdates(since revision: UInt64) -> [NodeUpdateEvent]? {
        guard revision < nodeUpdateRevision else { return [] }
        guard let oldest = nodeUpdateLog.first, revision >= oldest.revision - 1 else {
            return nil
        }
        return nodeUpdateLog.filter { $0.revision > revision }
    }

    func bumpTreeStructureRevision() {
        lastUpdatedNodeID = nil
        lastUpdatedNodeReloadChildren = false
        nodeUpdateLog.removeAll(keepingCapacity: true)
        treeStructureRevision &+= 1
    }

    private func recordNodeUpdate(id: UUID, reloadChildren: Bool) {
        lastUpdatedNodeID = id
        lastUpdatedNodeReloadChildren = reloadChildren
        nodeUpdateRevision &+= 1
        nodeUpdateLog.append(NodeUpdateEvent(
            revision: nodeUpdateRevision,
            nodeID: id,
            reloadChildren: reloadChildren
        ))
        if nodeUpdateLog.count > Self.maxNodeUpdateLogCount {
            nodeUpdateLog.removeFirst(nodeUpdateLog.count - Self.maxNodeUpdateLogCount)
        }
    }

    private func registerSubtrees(_ nodes: [FileNode]) {
        for node in nodes {
            nodesByID[node.id] = node
            if let children = node.children { registerSubtrees(children) }
        }
    }

    private func unregisterSubtree(_ node: FileNode) {
        nodesByID.removeValue(forKey: node.id)
        node.children?.forEach(unregisterSubtree)
    }
}
