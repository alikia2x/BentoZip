import Foundation

extension AppState {

    // MARK: - Navigation & Folder Queries

    public var navigationNodes: [FileNode] { navigationNodeIDs.compactMap { nodesByID[$0] } }

    /// Current archive-relative subfolder path based on the deepest active navigation node,
    /// or the unwrapped single top-level directory prefix when viewing an unwrapped archive root.
    public var currentSubfolderPath: String {
        if let raw = navigationNodes.last?.archiveRelativePath {
            return Self.normalizedArchiveRelativePath(raw)
        }
        if let unwrappedRootPath, !unwrappedRootPath.isEmpty {
            return Self.normalizedArchiveRelativePath(unwrappedRootPath)
        }
        return ""
    }

    /// Nodes inside the currently navigated folder (respecting `showHiddenFiles`), ignoring active search.
    public var currentFolderNodes: [FileNode] {
        _ = treeStructureRevision
        let raw: [FileNode]
        if let currentID = navigationNodeIDs.last, let current = nodesByID[currentID] {
            _ = nodeUpdateRevision
            raw = current.children ?? []
        } else {
            raw = rootNodes
        }
        return showHiddenFiles ? raw : raw.filter { !$0.isHidden }
    }

    /// Context-accurate packed size for the current view (root archive, subfolder, or search results).
    public var currentFolderPackedSize: Int64? {
        _ = treeStructureRevision
        _ = nodeUpdateRevision
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if navigationNodes.isEmpty && trimmedQuery.isEmpty {
            return totalPackedSize
        }
        if !navigationNodes.isEmpty && trimmedQuery.isEmpty {
            let sum = Self.recursivePackedSize(of: currentFolderNodes)
            return sum > 0 ? sum : nil
        }
        let matched = displayedNodes
        let matchedIDs = Set(matched.map(\.id))
        let topMatches = matched.filter { node in
            var ancestor = node.parent
            while let current = ancestor {
                if matchedIDs.contains(current.id) { return false }
                ancestor = current.parent
            }
            return true
        }
        let sum = Self.recursivePackedSize(of: topMatches)
        return sum > 0 ? sum : nil
    }

    private static func recursivePackedSize(of nodes: [FileNode]) -> Int64 {
        var total: Int64 = 0
        for node in nodes {
            if node.isDirectory, let children = node.children {
                total += recursivePackedSize(of: children)
            } else if let packed = node.packedSize, packed > 0 {
                total += packed
            }
        }
        return total
    }

    /// Visible immediate children of `node`, respecting `showHiddenFiles`.
    public func visibleChildren(of node: FileNode) -> [FileNode] {
        _ = nodeUpdateRevision
        let raw = node.children ?? []
        return showHiddenFiles ? raw : raw.filter { !$0.isHidden }
    }

    public var displayedNodes: [FileNode] {
        _ = treeStructureRevision
        _ = nodeUpdateRevision
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            return matchingNodes(for: trimmedQuery)
        }
        return currentFolderNodes
    }

    private func matchingNodes(for query: String) -> [FileNode] {
        var matches: [FileNode] = []
        func walk(_ nodes: [FileNode]) {
            for node in nodes {
                if !showHiddenFiles && node.isHidden {
                    continue
                }
                let nameMatched = node.name.localizedCaseInsensitiveContains(query)
                let pathMatched = node.archiveRelativePath?.localizedCaseInsensitiveContains(query) ?? false
                if nameMatched || pathMatched {
                    matches.append(node)
                }
                if let children = node.children {
                    walk(children)
                }
            }
        }
        walk(rootNodes)
        return matches
    }

    public var selectedNodes: [FileNode] { selectedEntryIDs.compactMap { nodesByID[$0] } }
    public var canNavigateUp: Bool { !navigationNodeIDs.isEmpty || isViewingNestedArchive }

    // MARK: - Navigation Stack Operations

    func pushNavigationNode(id: UUID) {
        clearSearchWithoutRevisionBump()
        navigationNodeIDs.append(id)
        selectedEntryIDs.removeAll()
        bumpTreeStructureRevision()
    }

    func popNavigationNode() {
        let hadSearch = !searchQuery.isEmpty || isSearchVisible
        guard !navigationNodeIDs.isEmpty || hadSearch else { return }
        clearSearchWithoutRevisionBump()
        if !navigationNodeIDs.isEmpty {
            navigationNodeIDs.removeLast()
        }
        selectedEntryIDs.removeAll()
        bumpTreeStructureRevision()
    }

    func truncateNavigation(to level: Int) {
        clearSearchWithoutRevisionBump()
        if level <= 0 {
            navigationNodeIDs.removeAll()
        } else {
            navigationNodeIDs.removeLast(navigationNodeIDs.count - min(level, navigationNodeIDs.count))
        }
        selectedEntryIDs.removeAll()
        bumpTreeStructureRevision()
    }

    func clearSearchWithoutRevisionBump() {
        suppressSearchRevisionBump = true
        defer { suppressSearchRevisionBump = false }
        if !searchQuery.isEmpty {
            searchQuery = ""
        }
        if isSearchVisible {
            isSearchVisible = false
        }
    }

    func clearNavigationAndSelection() {
        navigationNodeIDs.removeAll()
        selectedEntryIDs.removeAll()
        bumpTreeStructureRevision()
    }

    /// Restore navigation stack to the folder matching `targetPath` after refreshing an archive tree.
    func restoreNavigationPath(matchingArchiveRelativePath targetPath: String) {
        let cleanTarget = Self.normalizedArchiveRelativePath(targetPath)
        guard !cleanTarget.isEmpty else {
            clearNavigationAndSelection()
            return
        }

        var pathIDs: [UUID] = []
        var searchPool = rootNodes
        while let match = searchPool.first(where: { node in
            guard node.isDirectory, let rel = node.archiveRelativePath else { return false }
            let cleanNode = Self.normalizedArchiveRelativePath(rel)
            return cleanTarget == cleanNode || cleanTarget.hasPrefix(cleanNode + "/")
        }) {
            pathIDs.append(match.id)
            let cleanNode = Self.normalizedArchiveRelativePath(match.archiveRelativePath ?? "")
            if cleanNode == cleanTarget {
                break
            }
            searchPool = match.children ?? []
        }

        navigationNodeIDs = pathIDs
        selectedEntryIDs.removeAll()
        bumpTreeStructureRevision()
    }

    static func normalizedArchiveRelativePath(_ raw: String) -> String {
        var s = raw.replacingOccurrences(of: "\\", with: "/")
        while s.hasPrefix("./") { s.removeFirst(2) }
        while s.hasPrefix("/") { s.removeFirst() }
        while s.hasSuffix("/") { s.removeLast() }
        return s == "." ? "" : s
    }
}
