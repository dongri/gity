//
//  GitRepository.swift
//  GitY
//
//  Core Git repository model - Swift equivalent of PBGitRepository
//

import Foundation
import Combine

enum BranchFilterType: Int {
    case all = 0
    case localRemote = 1
    case selected = 2
}

class GitRepository: ObservableObject {
    // MARK: - Properties
    let url: URL
    @Published var currentBranch: GitRef?
    @Published var branches: [GitRef] = []
    @Published var remoteBranches: [GitRef] = []
    @Published var remotes: [String] = []
    @Published var tags: [GitRef] = []
    @Published var isLoadingTags: Bool = false
    @Published var totalTagCount: Int = 0
    @Published var stashes: [GitStash] = []
    @Published var submodules: [GitSubmodule] = []
    @Published var commits: [GitCommit] = []
    @Published var currentBranchFilter: BranchFilterType = .all
    @Published var hasChanges: Bool = false
    
    // Loading states for UI feedback
    @Published var isLoadingRefs: Bool = false
    @Published var isLoadingCommits: Bool = false
    @Published var isLoadingMoreCommits: Bool = false
    @Published var isLoadingIndex: Bool = false
    @Published var isInitializing: Bool = true
    
    // Index
    @Published var stagedFiles: [ChangedFile] = []
    @Published var unstagedFiles: [ChangedFile] = []
    
    // Index reloads can overlap (file watcher + stage/unstage); only newer results may be applied
    private var indexReloadGeneration = 0
    private var appliedIndexReloadGeneration = 0
    private var activeIndexReloads = 0
    
    private var fileWatcher = DirectoryWatcher()
    private let gitUpdatesPublisher = PassthroughSubject<String, Never>()
    private let repoUpdatesPublisher = PassthroughSubject<(), Never>()
    private var cancellables = Set<AnyCancellable>()
    
    // Limits for performance
    private let maxVisibleTags: Int = 30
    private let maxVisibleBranches: Int = 100
    private let initialCommitLimit: Int = 200
    
    // MARK: - Computed Properties
    var workingDirectory: URL {
        if url.lastPathComponent == ".git" {
            return url.deletingLastPathComponent()
        }
        return url
    }
    
    var gitDirectory: URL {
        if url.lastPathComponent == ".git" {
            return url
        }
        return url.appendingPathComponent(".git")
    }
    
    var projectName: String {
        return workingDirectory.lastPathComponent
    }
    
    var isBareRepository: Bool {
        let configPath = gitDirectory.appendingPathComponent("config")
        guard let content = try? String(contentsOf: configPath, encoding: .utf8) else {
            return false
        }
        return content.contains("bare = true")
    }
    
    /// The default branch name (main, master, etc.)
    @Published var defaultBranch: String = "main"
    
    // MARK: - Initialization
    init(url: URL) throws {
        self.url = url
        
        // Verify it's a git repository
        let gitDir = url.lastPathComponent == ".git" ? url : url.appendingPathComponent(".git")
        guard FileManager.default.fileExists(atPath: gitDir.path) else {
            throw GitError.notARepository
        }
        
        // Initial load - done in background, UI shows loading state
        Task { @MainActor in
            await self.initializeRepositoryAsync()
        }
    }
    
    // MARK: - Async Initialization
    @MainActor
    private func initializeRepositoryAsync() async {
        isInitializing = true
        
        // Load essential data first (current branch only) for quick UI response
        await loadCurrentBranchAsync()
        
        // Detect default branch (main or master)
        await detectDefaultBranch()
        
        await refreshRefsAndIndices()
        
        isInitializing = false
        
        // Load commits after UI is responsive
        await loadCommits()
        
        // Start watching .git/HEAD for branch changes (e.g., from terminal) & repo files
        startFileSystemWatcher()
        
        // Load secondary data in background (stashes, submodules)
        Task {
            await reloadStashesAsync()
            await reloadSubmodulesAsync()
        }
    }
    
    private func refreshRefsAndIndices() async {
        // Then load other data in parallel, but don't block
        async let refsTask: () = loadRefsInBackground()
        async let indexTask: () = reloadIndexAsync()
        
        // Wait for essential tasks
        await refsTask
        await indexTask
    }
    
    @MainActor
    private func detectDefaultBranch() async {
        // Try to get default branch from origin/HEAD
        let originHead = await runGitAsync(["symbolic-ref", "refs/remotes/origin/HEAD"])
        let trimmed = originHead.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if !trimmed.isEmpty && !trimmed.contains("fatal") && !trimmed.contains("error") {
            // Extract branch name from refs/remotes/origin/main -> main
            if let lastComponent = trimmed.components(separatedBy: "/").last {
                defaultBranch = lastComponent
                return
            }
        }
        
        // Fallback: Check if main or master exists locally
        let branchList = await runGitAsync(["branch", "--list", "main", "master"])
        let branchLines = branchList.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "* ", with: "") }
            .filter { !$0.isEmpty }
        
        if branchLines.contains("main") {
            defaultBranch = "main"
        } else if branchLines.contains("master") {
            defaultBranch = "master"
        } else {
            // Default to main if nothing found
            defaultBranch = "main"
        }
    }
    
    // MARK: - Repository Loading (All Async)
    @MainActor
    func reloadAll() async {
        isLoadingRefs = true
        
        // Run all loads in parallel
        async let refsTask: () = loadRefsInBackground()
        async let indexTask: () = reloadIndexAsync()
        async let stashesTask: () = reloadStashesAsync()
        async let submodulesTask: () = reloadSubmodulesAsync()
        
        await refsTask
        await indexTask
        await stashesTask
        await submodulesTask
        
        isLoadingRefs = false
    }
    
    @MainActor
    private func loadCurrentBranchAsync() async {
        let head = await runGitAsync(["symbolic-ref", "--short", "HEAD"])
        let trimmedHead = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedHead.isEmpty && !trimmedHead.contains("fatal") {
            currentBranch = GitRef(name: trimmedHead, type: .branch)
        }
    }
    
    @MainActor
    private func loadRefsInBackground() async {
        isLoadingRefs = true
        defer { isLoadingRefs = false }
        
        // Load branches, remotes, and tags in parallel
        async let branchesTask = loadBranchesAsync()
        async let remoteBranchesTask = loadRemoteBranchesAsync()
        async let remotesTask = loadRemotesAsync()
        async let tagsTask = loadTagsAsync()
        
        let (loadedBranches, loadedRemoteBranches, loadedRemotes, loadedTags) = await (branchesTask, remoteBranchesTask, remotesTask, tagsTask)
        
        branches = loadedBranches
        remoteBranches = loadedRemoteBranches
        remotes = loadedRemotes
        tags = loadedTags.tags
        totalTagCount = loadedTags.total
    }
    
    private func loadBranchesAsync() async -> [GitRef] {
        let output = await runGitAsync(["branch", "--format=%(refname:short)"])
        return output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .prefix(maxVisibleBranches)
            .map { GitRef(name: $0, type: .branch) }
    }
    
    private func loadRemoteBranchesAsync() async -> [GitRef] {
        let output = await runGitAsync(["branch", "-r", "--format=%(refname:short)"])
        return output.components(separatedBy: "\n")
            .filter { !$0.isEmpty && !$0.contains("HEAD") }
            .prefix(maxVisibleBranches)
            .map { GitRef(name: $0, type: .remoteBranch) }
    }
    
    private func loadRemotesAsync() async -> [String] {
        let output = await runGitAsync(["remote"])
        return output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
    }
    
    private func loadTagsAsync() async -> (tags: [GitRef], total: Int) {
        // Get count first
        let countOutput = await runGitAsync(["tag", "-l", "--sort=-version:refname"])
        let allTagNames = countOutput.components(separatedBy: "\n").filter { !$0.isEmpty }
        let total = allTagNames.count
        
        // Return limited tags
        let limitedTags = allTagNames.prefix(maxVisibleTags).map { GitRef(name: $0, type: .tag) }
        return (tags: limitedTags, total: total)
    }
    
    @MainActor
    func reloadTagsAsync() async {
        guard !isLoadingTags else { return }
        isLoadingTags = true
        defer { isLoadingTags = false }
        
        let result = await loadTagsAsync()
        tags = result.tags
        totalTagCount = result.total
    }
    
    @MainActor
    func loadMoreTags(currentCount: Int, batchSize: Int = 30) async {
        guard !isLoadingTags else { return }
        guard currentCount < totalTagCount else { return }
        
        isLoadingTags = true
        defer { isLoadingTags = false }
        
        let tagOutput = await runGitAsync(["tag", "-l", "--sort=-version:refname"])
        let allTagNames = tagOutput.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
        
        let endIndex = min(currentCount + batchSize, allTagNames.count)
        tags = Array(allTagNames.prefix(endIndex)).map { GitRef(name: $0, type: .tag) }
    }
    
    @MainActor
    func reloadStashesAsync() async {
        let output = await runGitAsync(["stash", "list", "--format=%H|%s"])
        stashes = output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .enumerated()
            .compactMap { index, line in
                let parts = line.components(separatedBy: "|")
                guard parts.count >= 2 else { return nil }
                return GitStash(index: index, sha: parts[0], message: parts[1])
            }
    }
    
    @MainActor
    func reloadSubmodulesAsync() async {
        let output = await runGitAsync(["submodule", "status"])
        submodules = output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.components(separatedBy: " ")
                guard parts.count >= 2 else { return nil }
                let sha = parts[0].trimmingCharacters(in: CharacterSet(charactersIn: "+-"))
                return GitSubmodule(path: parts[1], sha: sha)
            }
    }
    
    @MainActor
    func reloadIndexAsync() async {
        indexReloadGeneration += 1
        let generation = indexReloadGeneration
        activeIndexReloads += 1
        if !isLoadingIndex { isLoadingIndex = true }
        defer {
            activeIndexReloads -= 1
            if activeIndexReloads == 0 { isLoadingIndex = false }
        }
        
        // Run all index operations in parallel.
        // -z gives NUL-separated, unquoted paths, so non-ASCII (e.g. Japanese) and
        // special characters in file names survive exactly as they are on disk.
        // Only stdout is parsed, so warnings git prints on stderr can't end up as file entries.
        async let stagedTask = runGitStdoutAsync(["diff", "--cached", "--name-status", "-z"])
        async let unstagedTask = runGitStdoutAsync(["diff", "--name-status", "-z"])
        async let untrackedTask = runGitStdoutAsync(["ls-files", "-z", "--others", "--exclude-standard"])
        
        let (staged, unstaged, untracked) = await (stagedTask, unstagedTask, untrackedTask)
        
        // A reload that started later has already been applied; this result is stale
        // (e.g. it was read before a `git add` finished) and must not overwrite it.
        guard generation > appliedIndexReloadGeneration else { return }
        // Don't replace the lists with garbage parsed from an error message
        guard staged.status == 0, unstaged.status == 0, untracked.status == 0 else { return }
        appliedIndexReloadGeneration = generation
        
        let newStagedFiles = parseChangedFiles(staged.output, staged: true)
        
        let modifiedFiles = parseChangedFiles(unstaged.output, staged: false)
        let untrackedFiles = untracked.output.components(separatedBy: "\0")
            .filter { !$0.isEmpty }
            .map { ChangedFile(path: $0, status: .untracked, staged: false) }
        let newUnstagedFiles = modifiedFiles + untrackedFiles
        
        // Publish only real changes so the file lists aren't re-rendered on every refresh
        if !Self.sameFiles(stagedFiles, newStagedFiles) {
            stagedFiles = newStagedFiles
        }
        if !Self.sameFiles(unstagedFiles, newUnstagedFiles) {
            unstagedFiles = newUnstagedFiles
        }
        let newHasChanges = !newStagedFiles.isEmpty || !newUnstagedFiles.isEmpty
        if hasChanges != newHasChanges {
            hasChanges = newHasChanges
        }
    }
    
    private static func sameFiles(_ lhs: [ChangedFile], _ rhs: [ChangedFile]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy {
            $0.path == $1.path && $0.status == $1.status
                && $0.staged == $1.staged && $0.originalPath == $1.originalPath
        }
    }
    
    // Legacy sync methods - now just call async versions
    @MainActor
    func reloadRefs() async {
        await loadRefsInBackground()
    }
    
    @MainActor
    func reloadStashes() async {
        await reloadStashesAsync()
    }
    
    @MainActor
    func reloadSubmodules() async {
        await reloadSubmodulesAsync()
    }
    
    @MainActor
    func reloadIndex() async {
        await reloadIndexAsync()
    }
    
    private func parseChangedFiles(_ output: String, staged: Bool) -> [ChangedFile] {
        // Conflicted files appear twice in `git diff --name-status` (U then M);
        // keep only the first entry per path so the unmerged status wins.
        //
        // `--name-status -z` format: <status> NUL <path> NUL, and for renames/copies
        // <status><score> NUL <old path> NUL <new path> NUL.
        var seen = Set<String>()
        var files: [ChangedFile] = []
        let fields = output.components(separatedBy: "\0")
        var index = 0
        while index < fields.count {
            let statusField = fields[index]
            index += 1
            guard !statusField.isEmpty, index < fields.count else { continue }
            
            let status = FileStatus.from(gitStatus: statusField)
            var originalPath: String?
            if status == .renamed || status == .copied {
                originalPath = fields[index]
                index += 1
                guard index < fields.count else { break }
            }
            let path = fields[index]
            index += 1
            
            guard !path.isEmpty, seen.insert(path).inserted else { continue }
            // A copy leaves its source untouched, so only renames carry the old path along
            files.append(ChangedFile(
                path: path,
                status: status,
                staged: staged,
                originalPath: status == .renamed ? originalPath : nil
            ))
        }
        return files
    }
    
    // MARK: - Commit Loading (Async)
    private let commitBatchSize: Int = 200
    @Published var hasMoreCommits: Bool = true
    
    @MainActor
    func loadCommits() async {
        await loadCommitsAsync(limit: commitBatchSize)
    }
    
    @MainActor
    func loadCommitsAsync(limit: Int) async {
        isLoadingCommits = true
        defer { isLoadingCommits = false }
        
        let format = "%H|%h|%s|%an|%ae|%aI|%P|%D"
        let args: [String]
        
        switch currentBranchFilter {
        case .all:
            args = ["log", "--all", "-\(limit)", "--format=\(format)"]
        case .localRemote:
            args = ["log", "-\(limit)", "--format=\(format)"]
        case .selected:
            if let branch = currentBranch {
                args = ["log", branch.name, "-\(limit)", "--format=\(format)"]
            } else {
                args = ["log", "-\(limit)", "--format=\(format)"]
            }
        }
        
        let output = await runGitAsync(args)
        let loadedCommits = output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .compactMap { GitCommit.from(logLine: $0) }
        
        commits = loadedCommits
        hasMoreCommits = loadedCommits.count >= limit
    }
    
    @MainActor
    func loadMoreCommits() async {
        guard !isLoadingMoreCommits && !isLoadingCommits && hasMoreCommits else { return }
        
        isLoadingMoreCommits = true
        defer { isLoadingMoreCommits = false }
        
        let previousCount = commits.count
        let newLimit = previousCount + commitBatchSize
        let format = "%H|%h|%s|%an|%ae|%aI|%P|%D"
        var args: [String]
        
        switch currentBranchFilter {
        case .all:
            args = ["log", "--all", "-\(newLimit)", "--format=\(format)"]
        case .localRemote:
            args = ["log", "-\(newLimit)", "--format=\(format)"]
        case .selected:
            if let branch = currentBranch {
                args = ["log", branch.name, "-\(newLimit)", "--format=\(format)"]
            } else {
                args = ["log", "-\(newLimit)", "--format=\(format)"]
            }
        }
        
        let output = await runGitAsync(args)
        let loadedCommits = output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .compactMap { GitCommit.from(logLine: $0) }
        
        commits = loadedCommits
        hasMoreCommits = loadedCommits.count > previousCount
    }
    
    // MARK: - Commit Loading for Specific Ref (Branch/Tag/Remote)
    
    /// Currently selected ref for filtered commit loading
    @Published var selectedRef: GitRef?
    
    @MainActor
    func loadCommitsForRef(_ ref: GitRef?, filter: BranchFilterType) async {
        isLoadingCommits = true
        defer { isLoadingCommits = false }
        
        let format = "%H|%h|%s|%an|%ae|%aI|%P|%D"
        var args: [String]
        
        switch filter {
        case .all:
            args = ["log", "--all", "-\(commitBatchSize)", "--format=\(format)"]
        case .localRemote:
            args = ["log", "-\(commitBatchSize)", "--format=\(format)"]
        case .selected:
            if let ref = ref {
                // For tags, we need to use the tag name directly
                args = ["log", ref.name, "-\(commitBatchSize)", "--format=\(format)"]
            } else if let branch = currentBranch {
                args = ["log", branch.name, "-\(commitBatchSize)", "--format=\(format)"]
            } else {
                args = ["log", "-\(commitBatchSize)", "--format=\(format)"]
            }
        }
        
        let output = await runGitAsync(args)
        let loadedCommits = output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .compactMap { GitCommit.from(logLine: $0) }
        
        commits = loadedCommits
        selectedRef = ref
        hasMoreCommits = loadedCommits.count >= commitBatchSize
    }
    
    @MainActor
    func loadMoreCommitsForRef(_ ref: GitRef?, filter: BranchFilterType) async {
        guard !isLoadingMoreCommits && !isLoadingCommits && hasMoreCommits else { return }
        
        isLoadingMoreCommits = true
        defer { isLoadingMoreCommits = false }
        
        let previousCount = commits.count
        let newLimit = previousCount + commitBatchSize
        let format = "%H|%h|%s|%an|%ae|%aI|%P|%D"
        var args: [String]
        
        switch filter {
        case .all:
            args = ["log", "--all", "-\(newLimit)", "--format=\(format)"]
        case .localRemote:
            args = ["log", "-\(newLimit)", "--format=\(format)"]
        case .selected:
            if let ref = ref {
                args = ["log", ref.name, "-\(newLimit)", "--format=\(format)"]
            } else if let branch = currentBranch {
                args = ["log", branch.name, "-\(newLimit)", "--format=\(format)"]
            } else {
                args = ["log", "-\(newLimit)", "--format=\(format)"]
            }
        }
        
        let output = await runGitAsync(args)
        let loadedCommits = output.components(separatedBy: "\n")
            .filter { !$0.isEmpty }
            .compactMap { GitCommit.from(logLine: $0) }
        
        commits = loadedCommits
        hasMoreCommits = loadedCommits.count > previousCount
    }
    
    // MARK: - Git Operations (All Async)
    func stage(files: [ChangedFile]) async throws {
        // An untracked file that vanished since the last refresh would make
        // `git add` reject the whole batch, so leave those out.
        let workDir = workingDirectory
        let paths = files
            .filter { $0.status != .untracked || Self.itemExists(at: workDir.appendingPathComponent($0.path)) }
            .flatMap { $0.allPaths }
        
        let failure = await runPathCommand(["add"], paths: paths)
        // Reload before returning so callers see the new lists as soon as we're done
        await reloadIndexAsync()
        if let failure {
            throw GitError.stageFailed(failure)
        }
    }
    
    func unstage(files: [ChangedFile]) async throws {
        // No explicit HEAD: plain `git reset -- <paths>` also works before the first commit
        let failure = await runPathCommand(["reset", "-q"], paths: files.flatMap { $0.allPaths })
        await reloadIndexAsync()
        if let failure {
            throw GitError.unstageFailed(failure)
        }
    }
    
    func discard(files: [ChangedFile]) async throws {
        let paths = files.filter { $0.status != .untracked }.map { $0.path }
        let failure = await runPathCommand(["checkout"], paths: paths)
        
        // For untracked files, delete them
        for file in files where file.status == .untracked {
            try? FileManager.default.removeItem(at: workingDirectory.appendingPathComponent(file.path))
        }
        
        await reloadIndexAsync()
        if let failure {
            throw GitError.discardFailed(failure)
        }
    }
    
    /// Runs a path-taking git command (`add`, `reset`, `checkout`) for the given paths.
    /// Returns nil on success, or git's error output for whatever could not be processed.
    ///
    /// If the batch is rejected (git refuses the whole batch when a single path is bad),
    /// the paths are retried one by one so one bad entry doesn't block the others.
    private func runPathCommand(_ arguments: [String], paths: [String]) async -> String? {
        var seen = Set<String>()
        let uniquePaths = paths.filter { seen.insert($0).inserted }
        guard !uniquePaths.isEmpty else { return nil }
        
        let batch = await runGitWithPathsAsync(arguments, paths: uniquePaths)
        if batch.status == 0 { return nil }
        guard uniquePaths.count > 1 else { return batch.output }
        
        var errors: [String] = []
        for path in uniquePaths {
            let result = await runGitWithPathsAsync(arguments, paths: [path])
            if result.status != 0 {
                errors.append(result.output.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return errors.isEmpty ? nil : errors.joined(separator: "\n")
    }
    
    /// lstat-based existence check, so dangling symlinks still count as existing
    private static func itemExists(at url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
    }
    
    func commit(message: String, amend: Bool = false) async throws {
        var args = ["commit", "-m", message]
        if amend {
            args.append("--amend")
        }
        let (output, status) = await runGitWithStatusAsync(args)
        if status != 0 {
            throw GitError.commitFailed(output)
        }
        _ = await MainActor.run {
            Task {
                await self.reloadIndexAsync()
                await self.loadCommits()
            }
        }
    }
    
    func checkout(ref: GitRef) async throws {
        let (output, status) = await runGitWithStatusAsync(["checkout", ref.name])
        if status != 0 {
            throw GitError.checkoutFailed(output)
        }
        _ = await MainActor.run {
            Task {
                await self.loadCurrentBranchAsync()
                await self.loadRefsInBackground()
                await self.loadCommits()
            }
        }
    }
    
    func createBranch(name: String, at ref: String? = nil) async throws {
        var args = ["branch", name]
        if let ref = ref {
            args.append(ref)
        }
        let (output, status) = await runGitWithStatusAsync(args)
        if status != 0 {
            throw GitError.branchCreationFailed(output)
        }
        _ = await MainActor.run {
            Task {
                await self.loadRefsInBackground()
            }
        }
    }
    
    func createTag(name: String, message: String? = nil, at ref: String? = nil) async throws {
        var args = ["tag"]
        if let message = message {
            args += ["-a", name, "-m", message]
        } else {
            args.append(name)
        }
        if let ref = ref {
            args.append(ref)
        }
        let (output, status) = await runGitWithStatusAsync(args)
        if status != 0 {
            throw GitError.tagCreationFailed(output)
        }
        _ = await MainActor.run {
            Task {
                await self.loadRefsInBackground()
            }
        }
    }
    
    func deleteRef(_ ref: GitRef) async throws {
        let args: [String]
        switch ref.type {
        case .branch:
            args = ["branch", "-d", ref.name]
        case .remoteBranch:
            let parts = ref.name.components(separatedBy: "/")
            if parts.count >= 2 {
                args = ["push", parts[0], "--delete", parts.dropFirst().joined(separator: "/")]
            } else {
                throw GitError.invalidRef
            }
        case .tag:
            args = ["tag", "-d", ref.name]
        default:
            throw GitError.invalidRef
        }
        
        let (output, status) = await runGitWithStatusAsync(args)
        if status != 0 {
            throw GitError.deleteFailed(output)
        }
        _ = await MainActor.run {
            Task {
                await self.loadRefsInBackground()
            }
        }
    }
    
    func fetch(remote: String? = nil) async throws {
        var args = ["fetch"]
        if let remote = remote {
            args.append(remote)
        } else {
            args.append("--all")
        }
        let output = await runGitAsync(args)
        if output.contains("fatal") {
            throw GitError.fetchFailed(output)
        }
        _ = await MainActor.run {
            Task {
                await self.loadRefsInBackground()
                await self.loadCommits()
            }
        }
    }
    
    func pull(remote: String? = nil, rebase: Bool = false) async throws {
        var args = ["pull"]
        if rebase {
            args.append("--rebase")
        }
        if let remote = remote {
            args.append(remote)
        }
        let output = await runGitAsync(args)
        if output.contains("fatal") || output.contains("CONFLICT") {
            throw GitError.pullFailed(output)
        }
        _ = await MainActor.run {
            Task {
                await self.reloadAll()
                await self.loadCommits()
            }
        }
    }
    
    func push(remote: String? = nil, branch: String? = nil) async throws {
        var args = ["push"]
        if let remote = remote {
            args.append(remote)
        }
        if let branch = branch {
            args.append(branch)
        }
        
        let output = await runGitAsync(args)
        
        // Handle "no upstream branch" error automatically
        if output.contains("no upstream branch") {
            if let currentBranchName = currentBranch?.name {
                // Try setting upstream to origin by default
                let upstreamArgs = ["push", "--set-upstream", "origin", currentBranchName]
                let upstreamOutput = await runGitAsync(upstreamArgs)
                
                if upstreamOutput.contains("fatal") || upstreamOutput.contains("rejected") {
                    throw GitError.pushFailed(upstreamOutput)
                }
                return // Success
            }
        }
        
        if output.contains("fatal") || output.contains("rejected") {
            throw GitError.pushFailed(output)
        }
    }
    
    func stashSave(message: String? = nil, keepIndex: Bool = false) async throws {
        var args = ["stash", "push"]
        if keepIndex {
            args.append("--keep-index")
        }
        if let message = message {
            args += ["-m", message]
        }
        _ = await runGitAsync(args)
        _ = await MainActor.run {
            Task {
                await self.reloadStashesAsync()
                await self.reloadIndexAsync()
            }
        }
    }
    
    func stashPop(stash: GitStash? = nil) async throws {
        var args = ["stash", "pop"]
        if let stash = stash {
            args.append("stash@{\(stash.index)}")
        }
        let output = await runGitAsync(args)
        if output.contains("CONFLICT") {
            throw GitError.stashConflict(output)
        }
        _ = await MainActor.run {
            Task {
                await self.reloadStashesAsync()
                await self.reloadIndexAsync()
            }
        }
    }
    
    func stashApply(stash: GitStash? = nil) async throws {
        var args = ["stash", "apply"]
        if let stash = stash {
            args.append("stash@{\(stash.index)}")
        }
        let output = await runGitAsync(args)
        if output.contains("CONFLICT") {
            throw GitError.stashConflict(output)
        }
        _ = await MainActor.run {
            Task {
                await self.reloadIndexAsync()
            }
        }
    }
    
    func stashDrop(stash: GitStash) async throws {
        _ = await runGitAsync(["stash", "drop", "stash@{\(stash.index)}"])
        _ = await MainActor.run {
            Task {
                await self.reloadStashesAsync()
            }
        }
    }
    
    // MARK: - Diff (Async for performance)
    func diffAsync(for commit: GitCommit) async -> String {
        return await runGitAsync(["show", commit.sha, "--format=", "--stat-width=200", "-p"])
    }
    
    func diffAsync(for file: ChangedFile) async -> String {
        // --literal-pathspecs: file names containing *, ?, [ or a leading : are not patterns.
        // Renames pass both paths so git can still pair them up as a rename.
        if file.staged {
            return await runGitAsync(["--literal-pathspecs", "diff", "--cached", "--"] + file.allPaths)
        } else if file.status == .untracked {
            return await runGitAsync(["diff", "--no-index", "--", "/dev/null", file.path])
        } else {
            return await runGitAsync(["--literal-pathspecs", "diff", "--"] + file.allPaths)
        }
    }
    
    func diffStaged() async -> String {
        return await runGitAsync(["diff", "--cached"])
    }
    
    /// Get diff between two refs (branches, tags, commits)
    func diffBetweenRefs(from fromRef: String, to toRef: String) async -> String {
        return await runGitAsync(["diff", "\(fromRef)...\(toRef)", "--stat-width=200", "-p"])
    }
    
    /// Get diff summary (file list only) between two refs
    func diffSummaryBetweenRefs(from fromRef: String, to toRef: String) async -> String {
        return await runGitAsync(["diff", "\(fromRef)...\(toRef)", "--stat"])
    }
    
    // MARK: - Tree Operations
    
    /// Get file tree for a specific commit
    func getTreeAsync(for commit: GitCommit) async -> [TreeEntry] {
        let output = await runGitAsync(["ls-tree", "-r", "--long", "-z", commit.sha])
        return parseTreeOutput(output)
    }
    
    /// Get file content at a specific commit
    func getFileContentAsync(commit: GitCommit, path: String) async -> String {
        return await runGitAsync(["show", "\(commit.sha):\(path)"])
    }
    
    private func parseTreeOutput(_ output: String) -> [TreeEntry] {
        // NUL-separated (-z) so paths are never quoted or escaped by git
        return output.components(separatedBy: "\0")
            .filter { !$0.isEmpty }
            .compactMap { line -> TreeEntry? in
                // Format: <mode> <type> <object> <size>\t<path>
                // Example: 100644 blob abc123 1234    src/main.swift
                // Split at the first tab only: the path itself may contain tabs
                guard let tabIndex = line.firstIndex(of: "\t") else { return nil }
                
                let metaParts = line[..<tabIndex].components(separatedBy: " ").filter { !$0.isEmpty }
                guard metaParts.count >= 4 else { return nil }
                
                let mode = metaParts[0]
                let type = metaParts[1] // blob or tree
                let size = Int(metaParts[3]) ?? 0
                let path = String(line[line.index(after: tabIndex)...])
                
                return TreeEntry(
                    mode: mode,
                    type: type == "tree" ? .directory : .file,
                    path: path,
                    size: size
                )
            }
    }
    
    // MARK: - Git Command Execution
    
    /// Async git command execution - runs on background thread
    func runGitAsync(_ arguments: [String]) async -> String {
        await runGitWithStatusAsync(arguments).output
    }
    
    func runGitWithStatusAsync(_ arguments: [String]) async -> (output: String, status: Int32) {
        let workDir = workingDirectory
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.executeGitWithStatus(arguments: arguments, workingDirectory: workDir)
                continuation.resume(returning: result)
            }
        }
    }
    
    /// Like runGitWithStatusAsync, but returns stdout only (stderr is dropped) - for machine-parsed output
    private func runGitStdoutAsync(_ arguments: [String]) async -> (output: String, status: Int32) {
        let workDir = workingDirectory
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.executeGitRaw(arguments: arguments, workingDirectory: workDir)
                continuation.resume(returning: (result.stdout, result.status))
            }
        }
    }
    
    /// Runs a git command whose paths are fed through stdin (NUL-separated) instead of argv.
    ///
    /// Process re-encodes arguments in decomposed (NFD) form, which can stop names such as
    /// "が.txt" from matching what git has in its index. Stdin keeps the exact bytes git
    /// reported, and also avoids the argument-length limit with thousands of files.
    /// Retries briefly when another git process is holding index.lock.
    private func runGitWithPathsAsync(_ arguments: [String], paths: [String]) async -> (output: String, status: Int32) {
        let workDir = workingDirectory
        let fullArguments = ["--literal-pathspecs"] + arguments + ["--pathspec-from-file=-", "--pathspec-file-nul"]
        let input = Data(paths.map { $0 + "\0" }.joined().utf8)
        
        var result: (output: String, status: Int32) = ("", -1)
        for attempt in 0..<5 {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            result = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Self.executeGitWithStatus(
                        arguments: fullArguments,
                        workingDirectory: workDir,
                        standardInput: input
                    ))
                }
            }
            if result.status == 0 || !result.output.contains("index.lock") {
                break
            }
        }
        return result
    }
    
    /// Synchronous git execution - only use from background threads
    private func runGitSync(_ arguments: [String]) -> String {
        return Self.executeGit(arguments: arguments, workingDirectory: workingDirectory)
    }
    
    /// Static helper for running git commands to avoid self capture in closures
    private static func executeGit(arguments: [String], workingDirectory: URL) -> String {
        executeGitWithStatus(arguments: arguments, workingDirectory: workingDirectory).output
    }
    
    private static func executeGitWithStatus(
        arguments: [String],
        workingDirectory: URL,
        standardInput: Data? = nil
    ) -> (output: String, status: Int32) {
        let result = executeGitRaw(arguments: arguments, workingDirectory: workingDirectory, standardInput: standardInput)
        return (result.stdout + result.stderr, result.status)
    }
    
    private static func executeGitRaw(
        arguments: [String],
        workingDirectory: URL,
        standardInput: Data? = nil
    ) -> (stdout: String, stderr: String, status: Int32) {
        let process = Process()
        let pipe = Pipe()
        let errorPipe = Pipe()
        let inputPipe = standardInput != nil ? Pipe() : nil
        
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        // core.quotepath=false: print non-ASCII paths (e.g. Japanese file names) as UTF-8
        // instead of octal escapes like "\346\227\245" in diffs and other output.
        process.arguments = ["-c", "core.quotepath=false"] + arguments
        process.currentDirectoryURL = workingDirectory
        // Background status/diff refreshes must not take index.lock, or a concurrent commit fails.
        var environment = ProcessInfo.processInfo.environment
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        process.environment = environment
        process.standardOutput = pipe
        process.standardError = errorPipe
        if let inputPipe {
            process.standardInput = inputPipe
        }
        
        do {
            try process.run()
            
            if let inputPipe, let standardInput {
                let writer = inputPipe.fileHandleForWriting
                // If git exits early, writing must fail with an error rather than raise SIGPIPE
                _ = fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1)
                // Feed stdin from another thread so a large path list can't block the reads below
                DispatchQueue.global(qos: .userInitiated).async {
                    try? writer.write(contentsOf: standardInput)
                    try? writer.close()
                }
            }
            
            // Read data BEFORE waiting for exit to prevent deadlock when buffer fills up
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
            
            process.waitUntilExit()
            
            // Lossy decoding: a single non-UTF-8 byte (e.g. a Shift_JIS file in a diff)
            // must not blank out the entire output.
            let output = String(decoding: data, as: UTF8.self)
            let errorOutput = String(decoding: errorData, as: UTF8.self)
            
            return (output, errorOutput, process.terminationStatus)
        } catch {
            return ("", "Error: \(error.localizedDescription)", -1)
        }
    }
    
    @discardableResult
    func runGit(_ arguments: [String]) -> String {
        return runGitSync(arguments)
    }
    
    // MARK: - File Watching
    
    private func startFileSystemWatcher() {
        let path = url.path
        fileWatcher
            .publisher
            .flatMap { $0.pathList.publisher }
            .map { str -> String in
                var tmp = str
                tmp.trimPrefix(path)
                return tmp
            }
            .sink { [weak self] str in
                // cover the case where nested .git folders
                if str.starts(with: ".git/") || str.contains("/.git/") {
                    self?.gitUpdatesPublisher.send(str)
                } else {
                    self?.repoUpdatesPublisher.send()
                }
            }
            .store(in: &cancellables)
        
        gitUpdatesPublisher
            .filter {
                ["HEAD", "refs/heads", "refs/tags"].contains($0)
            }
            .debounce(for: .seconds(0.3), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { await self?.refreshBranchOnHeadChange() }
            }
            .store(in: &cancellables)
        
        repoUpdatesPublisher
            .debounce(for: .seconds(1.0), scheduler: RunLoop.main)
            .sink { [weak self] in
                Task { await self?.refreshRefsAndIndices() }
            }
            .store(in: &cancellables)
        
        if !fileWatcher.start(path) {
            print("Failed to start filesystem watcher")
        }
    }
    
    @MainActor
    private func refreshBranchOnHeadChange() async {
        // Reload current branch when HEAD changes
        await loadCurrentBranchAsync()
        // Reload refs to update the UI
        await loadRefsInBackground()
        // Reload commits for the new branch
        await loadCommits()
    }
}

// MARK: - Git Errors
enum GitError: LocalizedError {
    case notARepository
    case stageFailed(String)
    case unstageFailed(String)
    case discardFailed(String)
    case commitFailed(String)
    case checkoutFailed(String)
    case branchCreationFailed(String)
    case tagCreationFailed(String)
    case invalidRef
    case deleteFailed(String)
    case fetchFailed(String)
    case pullFailed(String)
    case pushFailed(String)
    case stashConflict(String)
    
    var errorDescription: String? {
        switch self {
        case .notARepository:
            return "Not a valid Git repository"
        case .stageFailed(let msg):
            return "Stage failed: \(msg)"
        case .unstageFailed(let msg):
            return "Unstage failed: \(msg)"
        case .discardFailed(let msg):
            return "Discard failed: \(msg)"
        case .commitFailed(let msg):
            return "Commit failed: \(msg)"
        case .checkoutFailed(let msg):
            return "Checkout failed: \(msg)"
        case .branchCreationFailed(let msg):
            return "Branch creation failed: \(msg)"
        case .tagCreationFailed(let msg):
            return "Tag creation failed: \(msg)"
        case .invalidRef:
            return "Invalid reference"
        case .deleteFailed(let msg):
            return "Delete failed: \(msg)"
        case .fetchFailed(let msg):
            return "Fetch failed: \(msg)"
        case .pullFailed(let msg):
            return "Pull failed: \(msg)"
        case .pushFailed(let msg):
            return "Push failed: \(msg)"
        case .stashConflict(let msg):
            return "Stash conflict: \(msg)"
        }
    }
}
