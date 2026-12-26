import Foundation
import Observation
import Synchronization

@MainActor @Observable
public final class AppModel {
    public private(set) var sources: [RepoSource] = []
    public private(set) var settings = AppSettings()
    public private(set) var organization = RepoOrganization()
    public private(set) var repos: [RepoRecord] = []
    public private(set) var sourceScanErrors: [UUID: [ScanIssue]] = [:]
    public private(set) var busy: Set<String> = []
    public private(set) var syncing: Set<String> = []
    /// Operations that started by themselves; the list shows no progress for them.
    public private(set) var quiet: Set<String> = []
    /// A Sync counts from the click on, also while it still waits for a quiet check.
    public func showsProgress(_ id: String) -> Bool { syncing.contains(id) || (busy.contains(id) && !quiet.contains(id)) }
    public private(set) var isRefreshing = false
    public var message: String?
    public var needsAttentionOnly = false
    public var searchText = ""
    public var selection: Set<String> = []

    @ObservationIgnored private let store: Store
    @ObservationIgnored private let serviceFactory: @Sendable (RepoLocation) -> RepoService
    @ObservationIgnored private let saveState: (StoredState) throws -> Void
    @ObservationIgnored private let openEditor: @Sendable (RepoLocation, RepositoryEditor) async -> CommandResult
    @ObservationIgnored private var persistenceEnabled = true
    @ObservationIgnored private let limiter = WorkLimiter()
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var started = false
    /// A file with an older list that could not be read, set when this copy started with an empty one.
    public private(set) var damagedListPath: String?
    /// Where the list and the copies of replaced setups are kept.
    public var dataFolder: String { (store.directory.path as NSString).abbreviatingWithTildeInPath.displayText }

    public enum SyncResult: Sendable {
        /// Nothing was started: the repository is gone, already at work, or can no longer be synced.
        case skipped, succeeded, failed
    }
    private struct SyncFailure {
        let branch: String, message: String
        /// Another branch was checked out during the Sync, and `branch` is that one.
        let switched: Bool
        var isDivergence: Bool {
            ["Not possible to fast-forward", "refusing to merge unrelated histories"].contains { message.localizedCaseInsensitiveContains($0) }
        }
        // As bytes: Swift treats two names as equal that differ only in their Unicode form.
        func isAbout(_ branch: String) -> Bool { self.branch.utf8.elementsEqual(branch.utf8) }
    }
    /// A failed fetch, kept until one succeeds. Automatic fetches skip some rounds after each
    /// failure, and stop after a failed sign-in: repeating those can lock the user out.
    /// `endpoint` is set when SSH could not connect to the repository's own machine; its status is then unknown too.
    private struct FetchFailure { let message: String; var count: Int, roundsToSkip: Int; let isSignIn: Bool, endpoint: String?; let date = ContinuousClock.now }
    @ObservationIgnored private var fetchFailures: [String: FetchFailure] = [:]
    /// SSH hosts that did not answer. Only the round in which that happened uses this.
    @ObservationIgnored private var unreachableHosts: [String: (message: String, date: ContinuousClock.Instant)] = [:]
    /// Checks that have not started a fetch and may end without one, with the fetches waiting for them.
    @ObservationIgnored private var checksWithoutFetch: [String: [CheckedContinuation<Void, Never>]] = [:]
    /// Syncs waiting for a check to end, at most one for each repository.
    @ObservationIgnored private var waitingSyncs: [String: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var unresponsiveSources: Set<UUID> = []
    /// Where the path of each local source really led at the last scan. Looking it up again could freeze the app.
    @ObservationIgnored private var realFolders: [String: String] = [:]
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var finishedScan = 0
    @ObservationIgnored private var scanWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var roundFetches = false
    /// Set when a round with fetches was asked for during one without; the value is its `automatic`.
    @ObservationIgnored private var missedRound: Bool?
    @ObservationIgnored private var lastLocalCheck: ContinuousClock.Instant?
    @ObservationIgnored private var syncFailures: [String: SyncFailure] = [:]

    public convenience init(store: Store = Store()) {
        self.init(store: store, serviceFactory: { RepoService(location: $0) })
    }

    init(store: Store, serviceFactory: @escaping @Sendable (RepoLocation) -> RepoService,
         saveState: ((StoredState) throws -> Void)? = nil,
         openEditor: @escaping @Sendable (RepoLocation, RepositoryEditor) async -> CommandResult = {
             await EditorLauncher().open($0, in: $1)
         }) {
        self.store = store
        self.serviceFactory = serviceFactory
        self.saveState = saveState ?? { try store.save($0) }
        self.openEditor = openEditor
        do {
            let loaded = try store.loadRecovering()
            sources = loaded.state.sources.map { source in
                if case .remote(let remote) = source { return .remote(remote.normalized) }
                return source
            }
            settings = loaded.state.settings
            organization = loaded.state.organization
            message = loaded.notice
            settings.fetchIntervalMinutes = settings.validatedInterval
            if sources.isEmpty {
                damagedListPath = store.newestDamagedFile().map { ($0.path as NSString).abbreviatingWithTildeInPath.displayText }
            }
        } catch {
            persistenceEnabled = false
            message = "Your saved list and settings could not be opened. The file was not changed, but anything you change now will be lost when you quit. Check that you can open the file, then restart Git Manager. \(error.localizedDescription)"
        }
    }

    public var orderedRepos: [RepoRecord] {
        let ordered = organization.ordered(repos)
        return organization.outline().flatMap { entry in ordered.filter { organization.groupByRepository[$0.id] == entry.id } }
            + ordered.filter { organization.groupByRepository[$0.id] == nil }
    }
    public var visibleRepos: [RepoRecord] { orderedRepos.filter(isVisible) }
    private var searchTerms: [Substring] { searchText.split(whereSeparator: \.isWhitespace) }
    public var isFiltering: Bool { needsAttentionOnly || !searchTerms.isEmpty }

    private func isVisible(_ repo: RepoRecord) -> Bool {
        guard !needsAttentionOnly || repo.status.needsAttention else { return false }
        return searchTerms.allSatisfy { term in
            repo.location.displayPath.localizedStandardContains(term)
                || (repo.status.isLoaded && repo.status.branch.localizedStandardContains(term))
        }
    }

    /// The list as shown. While a filter is on, every group with a match is open and the
    /// others are left out, without changing which groups the user has expanded.
    public var sidebarItems: [SidebarItem] {
        let filtering = isFiltering
        let ordered = organization.ordered(repos)
        let shown = filtering ? ordered.filter(isVisible) : ordered
        let outline = organization.outline()
        let groupIDs = Set(outline.map(\.id))
        let members = Dictionary(grouping: shown) { repo in
            organization.groupByRepository[repo.id].flatMap { groupIDs.contains($0) ? $0 : nil }
        }
        // The first and last repository of each group, including hidden ones, cannot move further.
        let all = filtering ? Dictionary(grouping: ordered) { organization.groupByRepository[$0.id] } : [:]
        func movable(_ repo: RepoRecord) -> SidebarItem.Moves {
            let group = organization.groupByRepository[repo.id]
            let siblings = filtering ? all[group] : members[group]
            return .init(up: siblings?.first?.id != repo.id, down: siblings?.last?.id != repo.id)
        }
        func attention(_ repos: [RepoRecord]?) -> Int { repos?.filter(\.status.needsAttention).count ?? 0 }
        var counts: [UUID: Int] = [:]
        var attentionCounts: [UUID: Int] = [:]
        // Children follow their parent in the outline, so in reverse their counts are final first.
        for entry in outline.reversed() {
            let total = counts[entry.id, default: 0] + (members[entry.id]?.count ?? 0)
            counts[entry.id] = total
            let waiting = attentionCounts[entry.id, default: 0] + attention(members[entry.id])
            attentionCounts[entry.id] = waiting
            if let parent = entry.group.parentID {
                counts[parent, default: 0] += total
                attentionCounts[parent, default: 0] += waiting
            }
        }
        let parents = Set(outline.compactMap(\.group.parentID))
        var items: [SidebarItem] = []
        for entry in filtering ? outline : organization.outline(visibleOnly: true) {
            let count = counts[entry.id, default: 0]
            if filtering && count == 0 { continue }
            items.append(.group(entry, count: count, attention: attentionCounts[entry.id, default: 0]))
            guard filtering || entry.group.isExpanded else { continue }
            let records = members[entry.id] ?? []
            items.append(contentsOf: records.map { .repository($0, depth: entry.depth + 1, canMove: movable($0)) })
            if records.isEmpty && !parents.contains(entry.id) { items.append(.empty(groupID: entry.id, depth: entry.depth + 1)) }
        }
        let ungrouped = members[nil] ?? []
        if filtering {
            if shown.isEmpty { return [.noMatches] }
            if ungrouped.isEmpty { return items }
        }
        items.append(.ungrouped(count: ungrouped.count, attention: attention(ungrouped)))
        if filtering || organization.ungroupedExpanded {
            items.append(contentsOf: ungrouped.map { .repository($0, depth: 1, canMove: movable($0)) })
            if ungrouped.isEmpty { items.append(.empty(groupID: nil, depth: 1)) }
        }
        return items
    }
    public var syncRepos: [RepoRecord] { orderedRepos.filter { $0.status.needsSync } }
    /// Repositories whose last check failed, so nothing is known about new commits.
    public var uncheckedRepos: [RepoRecord] { orderedRepos.filter { ($0.status.isStale || !$0.status.isLoaded) && $0.status.error != nil } }
    public var menuBarTitle: String { syncRepos.isEmpty ? "" : String(syncRepos.count) }
    public var selectedRepos: [RepoRecord] { orderedRepos.filter { selection.contains($0.id) } }
    public var selectedRepo: RepoRecord? { selection.count == 1 ? selectedRepos.first : nil }
    /// Selected repositories that Sync can handle now. Publishing a new branch stays a choice for one repository,
    /// and a branch that differs from its upstream both ways needs a decision first.
    public var selectedSyncRepos: [RepoRecord] {
        selectedRepos.filter { $0.status.needsSync && $0.status.canSync && !$0.status.publishesBranch
                && !($0.status.ahead > 0 && $0.status.behind > 0) && !showsProgress($0.id) }
    }
    public var selectedRemovalPlan: SourceRemovalPlan {
        SourceRemovalPlan.forRepositories(selection, sources: sources, repos: repos)
    }

    public func repositories(in groupID: UUID?, visibleOnly: Bool = true) -> [RepoRecord] {
        (visibleOnly ? visibleRepos : orderedRepos).filter { organization.groupByRepository[$0.id] == groupID }
    }

    public func setGroupExpanded(_ id: UUID?, to expanded: Bool) {
        if let id {
            guard let index = organization.groups.firstIndex(where: { $0.id == id }),
                  organization.groups[index].isExpanded != expanded else { return }
            organization.groups[index].isExpanded = expanded
        } else {
            guard organization.ungroupedExpanded != expanded else { return }
            organization.ungroupedExpanded = expanded
        }
        persist()
    }

    @discardableResult
    public func createGroup(named name: String, parentID: UUID? = nil) throws -> UUID {
        if let parentID, !organization.groups.contains(where: { $0.id == parentID }) {
            throw ValidationError.message("The parent group was removed.")
        }
        let group = RepoGroup(name: try validatedGroupName(name, parentID: parentID), parentID: parentID)
        organization.groups.append(group)
        expandGroupAncestors(parentID)
        persist()
        return group.id
    }

    public func renameGroup(_ id: UUID, to name: String) throws {
        guard let index = organization.groups.firstIndex(where: { $0.id == id }) else {
            throw ValidationError.message("This group was removed.")
        }
        let name = try validatedGroupName(name, parentID: organization.groups[index].parentID, excluding: id)
        guard organization.groups[index].name != name else { return }
        organization.groups[index].name = name
        persist()
    }

    private func validatedGroupName(_ name: String, parentID: UUID?, excluding id: UUID? = nil) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ValidationError.message("Enter a group name.") }
        guard !organization.children(of: parentID).contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw ValidationError.message("A group with this name already exists at this level.")
        }
        return name
    }

    /// Dissolves a group without removing any repository or source.
    public func removeGroup(_ id: UUID) {
        guard let removed = organization.groups.first(where: { $0.id == id }) else { return }
        // Promote children in place, preserving their subtrees and relative order.
        organization.groups = organization.outline().map(\.group)
        organization.groups.removeAll { $0.id == id }
        var siblingNames = organization.children(of: removed.parentID).map(\.name)
        for index in organization.groups.indices where organization.groups[index].parentID == id {
            let name = RepoOrganization.unusedName(organization.groups[index].name, among: siblingNames)
            organization.groups[index].name = name
            organization.groups[index].parentID = removed.parentID
            siblingNames.append(name)
        }
        for repoID in organization.groupByRepository.keys.filter({ organization.groupByRepository[$0] == id }) {
            organization.groupByRepository[repoID] = removed.parentID
        }
        persist()
    }

    public func moveGroup(_ id: UUID, by offset: Int) {
        guard let group = organization.groups.first(where: { $0.id == id }), offset == -1 || offset == 1 else { return }
        let siblings = organization.children(of: group.parentID)
        guard let index = siblings.firstIndex(where: { $0.id == id }), siblings.indices.contains(index + offset) else { return }
        let destination = index + offset
        let target = offset < 0 ? siblings[destination].id : siblings.indices.contains(destination + 1) ? siblings[destination + 1].id : nil
        moveGroup(id, to: group.parentID, before: target)
    }

    @discardableResult
    public func moveGroup(_ id: UUID, to parentID: UUID?, before targetID: UUID? = nil) -> Bool {
        let previous = organization
        guard organization.moveGroup(id, to: parentID, before: targetID) else { return false }
        expandGroupAncestors(parentID)
        if organization != previous { persist() }
        return true
    }

    public func canDropGroup(_ id: UUID, on targetID: UUID?, position: GroupDropPosition) -> Bool {
        guard let targetID else { return position == .inside && organization.canMoveGroup(id, to: nil) }
        guard id != targetID, let target = organization.groups.first(where: { $0.id == targetID }) else { return false }
        switch position {
        case .inside: return organization.canMoveGroup(id, to: targetID)
        case .before: return organization.canMoveGroup(id, to: target.parentID, before: targetID)
        case .after: return organization.canMoveGroup(id, to: target.parentID)
        }
    }

    @discardableResult
    public func dropSidebarItem(_ string: String, on groupID: UUID?, position: GroupDropPosition = .inside,
                                before repositoryID: String? = nil) -> Bool {
        guard let payload = SidebarDragPayload(string: string) else { return false }
        switch payload {
        case .group(let id):
            guard repositoryID == nil else { return false }
            return dropGroup(id, on: groupID, position: position)
        case .repository(let id):
            // Dragging one of several selected repositories moves all of them.
            return moveRepositories(selection.contains(id) ? selection : [id], to: groupID, before: repositoryID)
        }
    }

    @discardableResult
    public func dropGroup(_ id: UUID, on targetID: UUID?, position: GroupDropPosition) -> Bool {
        guard canDropGroup(id, on: targetID, position: position) else { return false }
        guard let targetID, let target = organization.groups.first(where: { $0.id == targetID }) else {
            return moveGroup(id, to: nil)
        }
        switch position {
        case .inside: return moveGroup(id, to: targetID)
        case .before: return moveGroup(id, to: target.parentID, before: targetID)
        case .after:
            let siblings = organization.children(of: target.parentID).filter { $0.id != id }
            guard let index = siblings.firstIndex(where: { $0.id == targetID }) else { return false }
            let next = siblings.indices.contains(index + 1) ? siblings[index + 1].id : nil
            return moveGroup(id, to: target.parentID, before: next)
        }
    }

    private func expandGroupAncestors(_ id: UUID?) {
        var next = id
        while let id = next, let index = organization.groups.firstIndex(where: { $0.id == id }) {
            organization.groups[index].isExpanded = true
            next = organization.groups[index].parentID
        }
    }

    /// Moves existing repositories in their current order, before a target or to the end of a group.
    @discardableResult
    public func moveRepositories(_ ids: Set<String>, to groupID: UUID?, before targetID: String? = nil) -> Bool {
        guard groupID == nil || organization.groups.contains(where: { $0.id == groupID }) else { return false }
        let ordered = organization.ordered(repos)
        let moved = ordered.filter { ids.contains($0.id) }.map(\.id)
        guard !moved.isEmpty else { return false }
        let movedIDs = Set(moved)
        if let targetID {
            guard !movedIDs.contains(targetID),
                  ordered.contains(where: { $0.id == targetID }),
                  organization.groupByRepository[targetID] == groupID else { return false }
        }
        let previous = organization
        // Keep temporarily unavailable repositories' positions and membership across scans.
        var order = organization.repositoryOrder
        let known = Set(order)
        order.append(contentsOf: ordered.map(\.id).filter { !known.contains($0) })
        order.removeAll { movedIDs.contains($0) }
        for id in moved { organization.groupByRepository[id] = groupID }
        let insertion: Int
        if let targetID, let index = order.firstIndex(of: targetID) {
            insertion = index
        } else if let last = order.lastIndex(where: { organization.groupByRepository[$0] == groupID }) {
            insertion = last + 1
        } else {
            insertion = order.count
        }
        order.insert(contentsOf: moved, at: insertion)
        organization.repositoryOrder = order
        if let groupID { expandGroupAncestors(groupID) }
        else { organization.ungroupedExpanded = true }
        if organization != previous { persist() }
        return true
    }

    public func canMoveRepository(_ id: String, by offset: Int) -> Bool {
        let records = repositories(in: organization.groupByRepository[id], visibleOnly: false)
        guard let index = records.firstIndex(where: { $0.id == id }) else { return false }
        return offset != 0 && records.indices.contains(index + offset)
    }

    public func moveRepository(_ id: String, by offset: Int) {
        guard canMoveRepository(id, by: offset) else { return }
        let group = organization.groupByRepository[id]
        let records = repositories(in: group, visibleOnly: false)
        guard let index = records.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        let target = offset < 0 ? records[destination].id : records.indices.contains(destination + 1) ? records[destination + 1].id : nil
        moveRepositories([id], to: group, before: target)
    }

    public func start() async {
        guard !started else { return }
        started = true
        await refreshAll(fetch: false, automatic: true)
        scheduleTimer()
        if settings.fetchesAutomatically { await refreshAll(automatic: true) }
    }

    public func setFetchesAutomatically(_ enabled: Bool) {
        settings.fetchesAutomatically = enabled
        persist()
    }

    public func setInterval(_ minutes: Int) {
        settings.fetchIntervalMinutes = min(1440, max(1, minutes))
        persist()
        if started { scheduleTimer() }
    }

    private func scheduleTimer() {
        timer?.cancel()
        let seconds = settings.validatedInterval * 60
        timer = Task { [weak self] in
            var last = (ContinuousClock.now, SuspendingClock.now)
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(seconds))
                    if Self.slept(elapsed: last.0.duration(to: .now), awake: last.1.duration(to: .now)) {
                        // An overdue round starts at once after waking, before Wi-Fi or a VPN is back.
                        self?.forgetFetchDelays()
                        try await Task.sleep(for: .seconds(20), clock: .suspending)
                    }
                } catch { return }
                guard let self else { return }
                last = (.now, .now)
                await self.refreshAll(fetch: self.settings.fetchesAutomatically, automatic: true)
            }
        }
    }

    /// `awake` leaves out the time the Mac slept.
    static func slept(elapsed: Duration, awake: Duration) -> Bool { elapsed - awake > .seconds(5) }

    /// Failures from before the Mac slept say little about the network now. Failed sign-ins stay paused.
    func forgetFetchDelays() {
        for (id, failure) in fetchFailures where !failure.isSignIn {
            fetchFailures[id]?.count = 0
            fetchFailures[id]?.roundsToSkip = 0
        }
    }

    /// Resolving a path on a disk that does not answer would freeze the app.
    private func comparablePath(_ folder: LocalFolderSource) -> String {
        unresponsiveSources.contains(folder.id) ? folder.path : RepoLocation.canonicalLocalPath(folder.path)
    }

    public func addLocal(_ url: URL) {
        let path = RepoLocation.canonicalLocalPath(url.path)
        guard !sources.contains(where: { if case .local(let folder) = $0 { comparablePath(folder) == path } else { false } }) else {
            message = "\(url.lastPathComponent.displayText) is already being watched."
            return
        }
        sources.append(.local(LocalFolderSource(path: path)))
        persist()
        Task { await sourcesChanged() }
    }

    public func addRemote(_ remote: RemoteRepoSource) throws {
        try remote.validate()
        let remote = remote.normalized
        guard !containsRemote(remote) else { throw ValidationError.message("This remote repository is already added.") }
        sources.append(.remote(remote))
        persist()
        Task { await sourcesChanged() }
    }

    /// Points an existing local folder source at a different folder, keeping its identity.
    public func updateLocal(_ sourceID: UUID, to url: URL) throws {
        guard let index = sources.firstIndex(where: { $0.id == sourceID }), case .local(var folder) = sources[index] else {
            throw ValidationError.message("This source was removed.")
        }
        let path = RepoLocation.canonicalLocalPath(url.path)
        guard !sources.contains(where: {
            if case .local(let other) = $0 { other.id != sourceID && comparablePath(other) == path } else { false }
        }) else { throw ValidationError.message("This folder is already added.") }
        let oldDiskAnswers = !unresponsiveSources.contains(sourceID)
        moveOrganization(from: oldDiskAnswers ? RepoLocation.formerLocalPath(folder.path) : folder.path, to: path,
                         oldDiskAnswers: oldDiskAnswers)
        folder.path = path
        replaceSource(at: index, with: .local(folder))
    }

    /// Replaces the host, port and path of the remote source with the same ID.
    public func updateRemote(_ remote: RemoteRepoSource) throws {
        try remote.validate()
        let remote = remote.normalized
        guard let index = sources.firstIndex(where: { $0.id == remote.id }), case .remote = sources[index] else {
            throw ValidationError.message("This source was removed.")
        }
        guard !containsRemote(remote) else { throw ValidationError.message("This remote repository is already added.") }
        let wasSelected = selectedRepos.contains { $0.sourceIDs.contains(remote.id) }
        if case .remote(let old) = sources[index] {
            replaceRepositoryID(RepoLocation(source: .remote(old), path: old.path).id,
                                with: RepoLocation(source: .remote(remote), path: remote.path).id)
        }
        replaceSource(at: index, with: .remote(remote))
        if wasSelected { selection.insert(RepoLocation(source: .remote(remote), path: remote.path).id) }
    }

    /// Every repository that has a place in the list, a group or an editor, also those not found at present.
    private var knownRepositoryIDs: Set<String> {
        Set(organization.repositoryOrder).union(organization.groupByRepository.keys).union(settings.repositoryEditors.keys)
    }

    private func replaceRepositoryID(_ oldID: String, with newID: String) {
        guard oldID != newID else { return }
        organization.replaceRepository(oldID, with: newID)
        if let editor = settings.repositoryEditors.removeValue(forKey: oldID) { settings.repositoryEditors[newID] = editor }
    }

    /// After a folder was moved or renamed, its repositories keep their group, order and editor.
    private func moveOrganization(from oldRoot: String, to newRoot: String, oldDiskAnswers: Bool) {
        let prefix = "local:" + oldRoot
        for id in knownRepositoryIDs where id == prefix || id.hasPrefix(prefix + "/") {
            let suffix = id.dropFirst(prefix.count)
            func isRepository(_ root: String) -> Bool { FileManager.default.fileExists(atPath: root + suffix + "/.git") }
            // A repository still at its old place was not moved; the new folder may hold another copy.
            if !(oldDiskAnswers && isRepository(oldRoot)), isRepository(newRoot) { replaceRepositoryID(id, with: "local:" + newRoot + suffix) }
        }
    }

    /// True when the next scan of a remaining local source will find this repository again.
    private func isInRemainingSource(_ repo: RepoRecord) -> Bool {
        guard case .local = repo.location.source else { return false }
        return isInRemainingSource(repo.location.path)
    }

    private func isInRemainingSource(_ localPath: String) -> Bool {
        let path = (localPath as NSString).pathComponents
        return sources.contains { source in
            roots(of: source).contains { path.starts(with: $0) && path.count - $0.count <= Scanner.maximumDepth }
        }
    }

    /// The folder of a local source as written and as it was found, in parts. Never looks at the disk.
    private func roots(of source: RepoSource) -> [[String]] {
        guard case .local(let folder) = source else { return [] }
        return Set([folder.path, realFolders[folder.path] ?? folder.path]).map { ($0 as NSString).pathComponents }
    }

    /// Forgets the place, group and editor of repositories that no source provides any more, also of those
    /// that were not found at the last scan.
    private func forgetRepositories(of removed: [RepoSource], listedBefore: Set<String>) {
        func remoteID(_ source: RepoSource) -> String? {
            guard case .remote(let remote) = source else { return nil }
            return RepoLocation(source: source, path: remote.path).id
        }
        let removedRoots = removed.flatMap(roots), removedRemotes = Set(removed.compactMap(remoteID))
        let remainingRemotes = Set(sources.compactMap(remoteID))
        let gone = knownRepositoryIDs.subtracting(repos.map(\.id)).filter { id in
            guard id.hasPrefix("local:") else { return removedRemotes.contains(id) && !remainingRemotes.contains(id) }
            let path = String(id.dropFirst("local:".count)), parts = (path as NSString).pathComponents
            return (listedBefore.contains(id) || removedRoots.contains { parts.starts(with: $0) }) && !isInRemainingSource(path)
        }
        organization.removeRepositories(gone)
        settings.repositoryEditors = settings.repositoryEditors.filter { !gone.contains($0.key) }
    }

    private func containsRemote(_ remote: RemoteRepoSource) -> Bool {
        let identity = RepoLocation(source: .remote(remote), path: remote.path).id
        return sources.contains {
            if case .remote(let source) = $0 { source.id != remote.id && RepoLocation(source: $0, path: source.path).id == identity }
            else { false }
        }
    }

    private func replaceSource(at index: Int, with source: RepoSource) {
        guard sources[index] != source else { return }
        sources[index] = source
        scanGeneration += 1 // A scan that runs now does not know the new source and would drop its selection.
        sourceScanErrors[source.id] = nil
        dropLocations(of: [source.id])
        persist()
        Task { await sourcesChanged() }
    }

    public func removeSource(_ sourceID: UUID) {
        removeSources([sourceID])
    }

    public func removeSources(_ ids: Set<UUID>) {
        let removed = sources.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        let listed = Set(repos.map(\.id))
        sources.removeAll { ids.contains($0.id) }
        sourceScanErrors = sourceScanErrors.filter { !ids.contains($0.key) }
        dropLocations(of: ids)
        forgetRepositories(of: removed, listedBefore: listed)
        persist()
    }

    /// Detaches repositories from the given sources; repositories still provided by another source stay.
    private func dropLocations(of ids: Set<UUID>) {
        let previous = repos
        repos = repos.compactMap { repo in
            let remaining = repo.locations.filter { !ids.contains($0.source.id) }
            return remaining.isEmpty ? nil : repo.withLocations(remaining)
        }
        selection.formIntersection(repos.map(\.id))
        let remaining = Set(repos.map(\.id))
        let removed = previous.filter { !remaining.contains($0.id) }
        for repo in removed {
            syncFailures[repo.id] = nil
            fetchFailures[repo.id] = nil
        }
        organization.removeRepositories(Set(removed.filter { !isInRemainingSource($0) }.map(\.id)))
    }

    public var configurationState: StoredState {
        StoredState(sources: sources, settings: settings, organization: organization)
    }

    public var configurationRemovalPlan: SourceRemovalPlan {
        SourceRemovalPlan(sourceIDs: Set(sources.map(\.id)), sources: sources, repos: repos)
    }

    public func exportConfiguration() throws -> String {
        try ConfigurationTransfer.export(configurationState, repositories: repos)
    }

    /// Save before changing live state. Return false when the reviewed setup has changed.
    @discardableResult
    public func importConfiguration(_ text: String, replacing expected: StoredState,
                                    removalPlan: SourceRemovalPlan) throws -> Bool {
        let imported = try ConfigurationTransfer.parse(text, current: settings)
        guard persistenceEnabled else {
            throw ValidationError.message("Your saved list could not be opened at launch, so nothing can be saved now. Fix that file and restart Git Manager, then import.")
        }
        guard !isRefreshing, busy.isEmpty else {
            throw ValidationError.message("Git Manager is still checking or syncing repositories. Try again when it has finished.")
        }
        guard configurationState == expected, configurationRemovalPlan == removalPlan else { return false }
        let kept = configurationState == StoredState() ? nil : try store.keepBeforeImport(exportConfiguration())
        do { try saveState(imported) }
        catch {
            // Nothing was replaced, and every new attempt would leave one more copy.
            if let kept { try? FileManager.default.removeItem(at: kept) }
            throw error
        }
        if let notice = store.takeNotice() { message = notice }
        sources = imported.sources
        settings = imported.settings
        organization = imported.organization
        repos = []
        sourceScanErrors = [:]
        selection = []
        needsAttentionOnly = false
        searchText = ""
        syncFailures = [:]
        fetchFailures = [:]
        if started { scheduleTimer() }
        Task { await refreshAll(fetch: false) }
        return true
    }

    private func persist() {
        guard persistenceEnabled else {
            message = "This change will be lost when you quit. Saving is disabled because the saved list could not be loaded."
            return
        }
        do {
            try saveState(StoredState(sources: sources, settings: settings, organization: organization))
            if let notice = store.takeNotice() { message = notice }
        } catch { message = "Your last change could not be saved: \(error.localizedDescription)" }
    }

    /// During a long refresh, at least list the new repositories; that refresh checks them at its end.
    private func sourcesChanged() async {
        if isRefreshing { await rescan() } else { await refreshAll(automatic: true) }
    }

    private func rescan() async {
        let sources = sources
        scanGeneration += 1
        let generation = scanGeneration
        let (outcomes, folders) = await withTaskGroup(of: (UUID, LocalScan.Outcome, path: String, real: String?).self) { group in
            for source in sources {
                guard case .local(let folder) = source else { continue }
                group.addTask {
                    let real = Mutex<String?>(nil)
                    let outcome = await LocalScan.run(source, path: folder.path) { path in
                        real.withLock { $0 = RepoLocation.formerLocalPath(path) }
                        return try Scanner().scan(in: path)
                    }
                    return (source.id, outcome, folder.path, real.withLock { $0 })
                }
            }
            var outcomes: [UUID: LocalScan.Outcome] = [:], folders: [String: String] = [:]
            for await (id, outcome, path, real) in group { outcomes[id] = outcome; folders[path] = real }
            return (outcomes, folders)
        }
        // An older scan does not know sources that were added since.
        guard generation == scanGeneration else { return }
        defer {
            finishedScan = generation
            let waiting = scanWaiters
            scanWaiters = []
            waiting.forEach { $0.resume() }
        }
        realFolders.merge(folders) { $1 }
        let existing = Dictionary(uniqueKeysWithValues: repos.map { ($0.id, $0) })
        // Compare whole sources, not IDs: an edited source keeps its ID but its old results are stale.
        let current = Set(self.sources)
        let currentSourceIDs = Set(sources.filter { current.contains($0) }.map(\.id))
        var found: [RepoLocation] = []
        var errors: [UUID: [ScanIssue]] = [:]
        var unresponsive: Set<UUID> = []
        for source in sources where currentSourceIDs.contains(source.id) {
            switch (source, outcomes[source.id]) {
            case (.remote(let remote), _): found.append(RepoLocation(source: source, path: remote.path))
            case (.local, .found(let locations, let issues)?):
                found += locations
                if !issues.isEmpty { errors[source.id] = issues }
            case (.local(let folder), _):
                found += repos.flatMap(\.locations).filter { $0.source.id == source.id }
                errors[source.id] = [ScanIssue(path: folder.path, message: "The disk did not answer. Repositories from the last check are still listed.")]
                unresponsive.insert(source.id)
            }
        }
        unresponsiveSources = unresponsive
        sourceScanErrors = errors
        var consolidated: [RepoRecord] = []
        var indices: [String: Int] = [:]
        for repo in found.map(RepoRecord.init(location:)) {
            if let index = indices[repo.id] {
                let previous = consolidated[index]
                consolidated[index] = previous.withLocations(previous.locations + repo.locations)
            } else {
                indices[repo.id] = consolidated.count
                consolidated.append(existing[repo.id]?.withLocations(repo.locations) ?? repo)
            }
        }
        for index in consolidated.indices where consolidated[index].sourceIDs.isSubset(of: unresponsive) {
            consolidated[index].status.isStale = true // Also turns Sync off.
        }
        repos = consolidated
        selection.formIntersection(repos.map(\.id))
        keepOrganizationOfRenamedFolders()
    }

    /// After a scan was overtaken by a newer one, its result says nothing; the newer one always ends.
    private func waitForNewestScan() async {
        while finishedScan != scanGeneration { await withCheckedContinuation { scanWaiters.append($0) } }
    }

    /// Repositories are known by their real path. Renaming a folder from "work" to "Work", or moving a watched
    /// folder and leaving a symbolic link, changes that path although the source still finds them.
    /// They keep their group, order and editor. Not so behind a link below a watched folder: scans skip those.
    private func keepOrganizationOfRenamedFolders() {
        let listed = Set(repos.map(\.id))
        let missing = knownRepositoryIDs.subtracting(listed)
        // Not by their place in the order: every move in the list gives all listed repositories one.
        var new = listed.filter { organization.groupByRepository[$0] == nil && settings.repositoryEditors[$0] == nil }
        // Waits until every disk answers: resolving a path on a dead one would freeze the app.
        guard !missing.isEmpty, !new.isEmpty, unresponsiveSources.isEmpty else { return }
        let roots = sources.flatMap { source -> [(from: String, to: String)] in
            guard case .local(let folder) = source else { return [] }
            let real = realFolders[folder.path] ?? folder.path
            return [(folder.path + "/", real + "/"), (real + "/", real + "/")]
        }
        let candidates = Set(new.map { $0.lowercased() })
        // Looked up on disk only when the scan just found a path like it: any other may lead to a dead disk.
        func mayBeRenamed(_ old: String) -> Bool {
            guard old.hasPrefix("local:") else { return false }
            let path = String(old.dropFirst("local:".count)) + "/"
            return roots.contains { root in
                path.lowercased().hasPrefix(root.from.lowercased())
                    && candidates.contains(String(("local:" + root.to + path.dropFirst(root.from.count)).lowercased().dropLast()))
            }
        }
        var changed = false
        for old in missing.sorted() where mayBeRenamed(old) {
            // The old path itself must lead to the repository now. A similar name is not enough.
            let id = "local:" + RepoLocation.canonicalLocalPath(String(old.dropFirst("local:".count)))
            guard new.remove(id) != nil else { continue }
            replaceRepositoryID(old, with: id)
            changed = true
        }
        if changed { persist() }
    }

    private func isUnresponsive(_ repo: RepoRecord) -> Bool { repo.sourceIDs.isSubset(of: unresponsiveSources) }

    /// Checks local repositories again after the user worked in another app or the Mac woke up.
    public func refreshLocal() async {
        // Not the time of day: it can be set back.
        guard started, !isRefreshing, lastLocalCheck.map({ $0.duration(to: .now) > .seconds(10) }) ?? true else { return }
        lastLocalCheck = .now
        // Finds new repositories, and disks that stopped answering while the Mac slept.
        await rescan()
        guard !isRefreshing else { return }
        // A command on a dead disk may never end and would keep its place in the queue.
        let ids = repos.filter { if case .local = $0.location.source { !isUnresponsive($0) } else { false } }.map(\.id)
        await withTaskGroup(of: Void.self) { group in
            for id in ids { group.addTask { await self.refresh(id, fetch: false, automatic: true) } }
        }
    }

    public func refreshAll(fetch: Bool = true, automatic: Bool = false) async {
        guard !isRefreshing else {
            if fetch && !roundFetches { missedRound = automatic && missedRound ?? true }
            return
        }
        isRefreshing = true
        roundFetches = fetch
        let started = ContinuousClock.now
        let scannedSources = sources
        await rescan()
        let ids = repos.filter { !isUnresponsive($0) }.map(\.id)
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            for _ in 0..<min(4, ids.count) {
                let id = ids[next]
                next += 1
                group.addTask { await self.refresh(id, fetch: fetch, automatic: automatic, roundStart: started) }
            }
            while await group.next() != nil {
                if next < ids.count {
                    let id = ids[next]
                    next += 1
                    group.addTask { await self.refresh(id, fetch: fetch, automatic: automatic, roundStart: started) }
                }
            }
        }
        isRefreshing = false
        let missed = missedRound
        missedRound = nil
        // Include sources added while the discovery pass was in progress.
        if sources != scannedSources || missed != nil {
            await refreshAll(fetch: fetch || missed != nil, automatic: automatic && missed ?? true)
        }
    }

    public func refreshSelected() async {
        let started = ContinuousClock.now
        await withTaskGroup(of: Void.self) { group in
            for id in selection { group.addTask { await self.refresh(id, roundStart: started) } }
        }
    }

    /// `automatic` marks work the user did not ask for: it shows no progress and may skip the fetch.
    /// `roundStart` is set when this is one of several: a host that refuses one, or does not answer, is not asked for the rest.
    public func refresh(_ id: String, fetch: Bool = true, automatic: Bool = false, roundStart: ContinuousClock.Instant? = nil) async {
        // Before the wait below, because a check can start during the scan.
        if let repo = repos.first(where: { $0.id == id }), isUnresponsive(repo) {
            await rescan()
            await waitForNewestScan()
        }
        var waitingSince: ContinuousClock.Instant?
        // Such a check keeps the repository busy; a fetch asked for meanwhile must not get lost.
        while fetch, checksWithoutFetch[id] != nil {
            waitingSince = waitingSince ?? .now
            if !automatic { quiet.remove(id) }
            await withCheckedContinuation { checksWithoutFetch[id, default: []].append($0) }
        }
        if !automatic { quiet.remove(id) } // An automatic fetch that runs now is what the user asked for.
        guard !busy.contains(id), var repo = repos.first(where: { $0.id == id }), !isUnresponsive(repo) else { return }
        busy.insert(id)
        if automatic && repo.status.isLoaded { quiet.insert(id) }
        if automatic || !fetch { checksWithoutFetch[id] = [] }
        await limiter.acquire(first: !automatic)
        // The source may have been removed while this waited for its turn.
        guard let current = repos.first(where: { $0.id == id }) else {
            await limiter.release()
            endRefresh(id)
            return
        }
        repo = current
        let service = serviceFactory(repo.location)
        var lastFetch = repo.status.lastFetch
        let endpoint = Self.endpoint(repo)
        // Every further failed sign-in brings a lockout closer, also those for other repositories on that host.
        // A repository that was never checked is tried once, for example one the user has just added.
        let paused = automatic && (repo.status.isLoaded || repo.status.error != nil)
        // A refusal that arrived while this waited is recent enough: asking again would be one more failed sign-in.
        let refused = refusal(by: endpoint, since: roundStart ?? waitingSince, orEarlier: paused)
        let noAnswer = refused == nil ? missingAnswer(from: endpoint, since: roundStart) : nil
        var unreachable = refused != nil || noAnswer != nil
        if !unreachable && fetch && !(automatic && skipsAutomaticFetch(id)) {
            stopWaiting(for: id)
            let result = await service.fetch()
            if result.succeeded {
                lastFetch = Date()
                fetchFailures[id] = nil
            } else {
                // ssh itself failed: asking the same host for its status would only wait once more.
                unreachable = endpoint != nil && result.exitCode == 255
                recordFetchFailure(result.failureMessage, for: id, endpoint: unreachable ? endpoint : nil)
                if unreachable { recordMissingAnswer(result.failureMessage, from: endpoint) }
            }
        }
        var error = Self.explanation(refused ?? fetchFailures[id])
        if let noAnswer {
            // As in a check of its own: keep only a failure that is not about reaching the host.
            error = [fetchFailures[id]?.endpoint == nil ? error : nil, noAnswer].compactMap { $0 }.joined(separator: "\n")
        }
        var snapshot: RepoSnapshot
        if unreachable {
            var status = RepoStatus()
            status.error = error
            snapshot = RepoSnapshot(status: status, commits: [])
        } else {
            // An old failure to reach the host says nothing any more once the host answers.
            if fetchFailures[id]?.endpoint != nil { error = nil }
            snapshot = await service.snapshot(lastFetch: lastFetch, operationError: error)
            if let endpoint {
                if snapshot.status.isLoaded {
                    fetchFailures = fetchFailures.filter { $0.value.endpoint != endpoint }
                    unreachableHosts[endpoint] = nil
                } else if let message = snapshot.connectionFailure {
                    if GitErrorSummary.isSignInFailure(message) {
                        recordFetchFailure(message, for: id, endpoint: endpoint)
                        snapshot.status.error = Self.explanation(fetchFailures[id]) ?? message
                    } else { recordMissingAnswer(message, from: endpoint) }
                }
            }
        }
        if let failure = syncFailures[id], snapshot.status.isLoaded {
            // Keep the reason of a failed Sync until it is resolved or no longer applies.
            let pushedElsewhere = snapshot.status.upstream == nil && !snapshot.commits.isEmpty
                && !snapshot.commits.contains(where: \.isUnpushed)
            let resolved = !failure.isAbout(snapshot.status.branch) || (pushedElsewhere && !failure.switched)
                || (failure.isDivergence && snapshot.status.upstream != nil && !snapshot.status.upstreamGone && snapshot.status.behind == 0)
                || (snapshot.status.upstream != nil && !snapshot.status.upstreamGone
                    && snapshot.status.ahead == 0 && snapshot.status.behind == 0)
            if resolved { syncFailures[id] = nil }
            else if error == nil {
                snapshot.status.error = [failure.message, snapshot.status.error].compactMap { $0 }.joined(separator: "\n")
            }
        }
        apply(snapshot, to: id)
        await limiter.release()
        endRefresh(id)
    }

    private func endRefresh(_ id: String) {
        busy.remove(id)
        quiet.remove(id)
        waitingSyncs.removeValue(forKey: id)?.resume()
        stopWaiting(for: id)
    }

    private func stopWaiting(for id: String) {
        for waiting in checksWithoutFetch.removeValue(forKey: id) ?? [] { waiting.resume() }
    }

    private static func explanation(_ failure: FetchFailure?) -> String? {
        failure.map { $0.isSignIn ? $0.message + "\nGit Manager will not try again by itself. Refresh this repository to try again." : $0.message }
    }

    /// Two ports on one host can be different machines with different keys.
    private static func endpoint(_ repo: RepoRecord) -> String? {
        guard case .remote(let remote) = repo.location.source else { return nil }
        return remote.host + " " + (remote.port.map(String.init) ?? "")
    }

    private func refusal(by endpoint: String?, since date: ContinuousClock.Instant?, orEarlier: Bool = false) -> FetchFailure? {
        guard let endpoint, orEarlier || date != nil else { return nil }
        return fetchFailures.values.first { failure in
            failure.isSignIn && failure.endpoint == endpoint && (orEarlier || date.map { failure.date >= $0 } == true)
        }
    }

    private func missingAnswer(from endpoint: String?, since roundStart: ContinuousClock.Instant?) -> String? {
        guard let endpoint, let roundStart, let host = unreachableHosts[endpoint], host.date >= roundStart else { return nil }
        return host.message
    }

    private func recordMissingAnswer(_ message: String, from endpoint: String?) {
        guard let endpoint, GitErrorSummary.isMissingAnswer(message) else { return }
        unreachableHosts[endpoint] = (message, .now)
    }

    private func skipsAutomaticFetch(_ id: String) -> Bool {
        guard var failure = fetchFailures[id] else { return false }
        if failure.isSignIn { return true }
        guard failure.roundsToSkip > 0 else { return false }
        failure.roundsToSkip -= 1
        fetchFailures[id] = failure
        return true
    }

    private func recordFetchFailure(_ message: String, for id: String, endpoint: String?) {
        guard repos.contains(where: { $0.id == id }) else { return } // Removed while this ran.
        let count = (fetchFailures[id]?.count ?? 0) + 1
        // The first failure is retried at once, then after 1, 3 and at most 7 skipped rounds, or about two hours.
        let rounds = min((1 << min(count - 1, 3)) - 1, 120 / settings.validatedInterval)
        fetchFailures[id] = FetchFailure(message: message, count: count, roundsToSkip: rounds,
                                         isSignIn: GitErrorSummary.isSignInFailure(message), endpoint: endpoint)
    }

    /// Syncs what the user chose. Returns one sentence that says how it went, for VoiceOver.
    @discardableResult
    public func sync(_ chosen: [RepoRecord]) async -> String? {
        let started: ContinuousClock.Instant? = chosen.count > 1 ? .now : nil
        var results = await withTaskGroup(of: (RepoRecord, SyncResult).self) { group in
            for repo in chosen {
                group.addTask { (repo, await self.sync(repo.id, displayed: repo.status, roundStart: started)) }
            }
            var results: [(RepoRecord, SyncResult)] = []
            for await result in group { results.append(result) }
            return results
        }
        results.removeAll { result in !repos.contains { $0.id == result.0.id } }
        if chosen.count == 1, let (repo, result) = results.first {
            switch result {
            case .succeeded: return "\(repo.location.name) synced"
            case .failed: return "Sync failed for \(repo.location.name)"
            case .skipped: return "\(repo.location.name) was not synced"
            }
        }
        let skipped = chosen.filter { repo in results.contains { $0.0.id == repo.id && $0.1 == .skipped } }.map(\.location.name)
        if !skipped.isEmpty {
            let names = skipped.prefix(10).joined(separator: ", ") + (skipped.count > 10 ? " and \(skipped.count - 10) more" : "")
            message = "Not synced: \(names). They were busy, had changed or could not be checked. Look at them, then sync again."
        }
        let counts = [(SyncResult.succeeded, "synced"), (.failed, "failed"), (.skipped, "not synced")].compactMap { kind, text in
            let count = results.count { $0.1 == kind }
            return count == 0 ? nil : "\(count) \(text)"
        }
        return counts.isEmpty ? nil : counts.joined(separator: ", ")
    }

    /// `displayed` is the status the user saw when choosing Sync; without it, the one listed now.
    /// `roundStart` is set when several repositories are synced together.
    @discardableResult
    public func sync(_ id: String, displayed: RepoStatus? = nil, roundStart: ContinuousClock.Instant? = nil) async -> SyncResult {
        // Taken before the wait: what the check finds meanwhile is not what the user chose to sync.
        guard !showsProgress(id), let displayed = displayed ?? repos.first(where: { $0.id == id })?.status, displayed.canSync else { return .skipped }
        syncing.insert(id)
        defer { syncing.remove(id) }
        // Holds no place in the limiter, which the check may still need.
        var waitingSince: ContinuousClock.Instant?
        while busy.contains(id) {
            waitingSince = waitingSince ?? .now
            await withCheckedContinuation { waitingSyncs[id] = $0 }
        }
        guard let repo = repos.first(where: { $0.id == id }), repo.status.canSync else { return .skipped }
        busy.insert(id)
        defer { busy.remove(id) }
        await limiter.acquire(first: true)
        // The source may have been removed while this waited for its turn.
        guard repos.contains(where: { $0.id == id }) else {
            await limiter.release()
            return .skipped
        }
        let endpoint = Self.endpoint(repo)
        let unreachable = Self.explanation(refusal(by: endpoint, since: roundStart ?? waitingSince)) ?? missingAnswer(from: endpoint, since: roundStart)
        if let unreachable {
            var status = RepoStatus()
            status.error = unreachable
            apply(RepoSnapshot(status: status, commits: []), to: id)
            await limiter.release()
            return .failed
        }
        let outcome = await serviceFactory(repo.location).sync(lastFetch: repo.status.lastFetch, displayed: displayed)
        let isListed = repos.contains { $0.id == id }
        if let message = outcome.snapshot.connectionFailure {
            if GitErrorSummary.isSignInFailure(message) { recordFetchFailure(message, for: id, endpoint: endpoint) }
            else { recordMissingAnswer(message, from: endpoint) }
        } else if let endpoint, outcome.snapshot.status.isLoaded {
            fetchFailures = fetchFailures.filter { $0.value.endpoint != endpoint }
            unreachableHosts[endpoint] = nil
        }
        if outcome.result.succeeded || !isListed {
            syncFailures[id] = nil
        } else {
            // Under the branch found at the end: a warning that this one was moved must stay with it.
            let branch = outcome.snapshot.status.isLoaded ? outcome.snapshot.status.branch : displayed.branch
            syncFailures[id] = SyncFailure(branch: branch, message: "The last Sync failed.\n" + outcome.result.failureMessage,
                                           switched: !branch.utf8.elementsEqual(displayed.branch.utf8))
        }
        if outcome.result.succeeded { fetchFailures[id] = nil }
        apply(outcome.snapshot, to: id)
        await limiter.release()
        return outcome.result.succeeded ? .succeeded : .failed
    }

    public func preferredEditor(for id: String) -> RepositoryEditor {
        settings.repositoryEditors[id] ?? .zed
    }

    public func openRepository(_ id: String, in editor: RepositoryEditor? = nil) async {
        guard let repo = repos.first(where: { $0.id == id }) else { return }
        let editor = editor ?? preferredEditor(for: id)
        if settings.repositoryEditors[id] != editor {
            settings.repositoryEditors[id] = editor
            persist()
        }
        let result = await openEditor(repo.location, editor)
        if !result.succeeded { message = "Could not open \(repo.location.name) in \(editor.name). \(result.failureMessage)" }
    }

    private func apply(_ snapshot: RepoSnapshot, to id: String) {
        guard let index = repos.firstIndex(where: { $0.id == id }) else { return }
        guard snapshot.status.isLoaded || !repos[index].status.isLoaded else {
            // Keep what was known; a failed check says nothing about the branch or its commits.
            repos[index].status.isStale = true
            repos[index].status.error = snapshot.status.error
            return
        }
        // Unchanged values would still redraw the whole list.
        if repos[index].status != snapshot.status { repos[index].status = snapshot.status }
        if repos[index].commits != snapshot.commits { repos[index].commits = snapshot.commits }
    }
}
