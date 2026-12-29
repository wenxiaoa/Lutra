import Foundation

// MARK: - Per-Profile Resume Hiding & Library Display Preferences

extension EmbyService {
    static func hiddenResumeStorageKey(for profileId: String) -> String {
        "emby_hidden_resume_\(profileId)"
    }

    static func hiddenLibrariesKey(for profileId: String) -> String {
        "emby_hidden_libs_\(profileId)"
    }

    static func orderedLibrariesKey(for profileId: String) -> String {
        "emby_ordered_libs_\(profileId)"
    }

    private var hiddenResumeStorageKey: String? {
        guard let pid = activeProfileId, !pid.isEmpty else { return nil }
        return Self.hiddenResumeStorageKey(for: pid)
    }

    func loadHiddenResumeIds() -> Set<String> {
        guard let key = hiddenResumeStorageKey else { return [] }
        let arr = defaults.stringArray(forKey: key) ?? []
        return Set(arr)
    }

    func markHiddenFromResume(_ itemId: String) {
        guard let key = hiddenResumeStorageKey else { return }
        var current = loadHiddenResumeIds()
        current.insert(itemId)
        defaults.set(Array(current), forKey: key)
    }

    func unmarkHiddenFromResume(_ itemId: String) {
        guard let key = hiddenResumeStorageKey else { return }
        var current = loadHiddenResumeIds()
        if current.remove(itemId) != nil {
            defaults.set(Array(current), forKey: key)
        }
    }

    // MARK: - Library Visibility & Ordering Customization (Per Server Profile)

    private var hiddenLibrariesKey: String? {
        guard let pid = activeProfileId, !pid.isEmpty else { return nil }
        return Self.hiddenLibrariesKey(for: pid)
    }

    private var orderedLibrariesKey: String? {
        guard let pid = activeProfileId, !pid.isEmpty else { return nil }
        return Self.orderedLibrariesKey(for: pid)
    }

    func loadHiddenLibraryIds() -> Set<String> {
        guard let key = hiddenLibrariesKey else { return [] }
        return Set(defaults.stringArray(forKey: key) ?? [])
    }

    func loadOrderedLibraryIds() -> [String] {
        guard let key = orderedLibrariesKey else { return [] }
        return defaults.stringArray(forKey: key) ?? []
    }

    func isLibraryHidden(_ libId: String) -> Bool {
        _ = libraryPrefsRevision
        return loadHiddenLibraryIds().contains(libId)
    }

    var orderedAllLibraries: [EmbyItem] {
        _ = libraryPrefsRevision
        return sortLibrariesByUserOrder(libraries)
    }

    var visibleLibraries: [EmbyItem] {
        _ = libraryPrefsRevision
        let hidden = loadHiddenLibraryIds()
        return sortLibrariesByUserOrder(libraries).filter { !hidden.contains($0.Id) }
    }

    func sortLibrariesByUserOrder(_ input: [EmbyItem]) -> [EmbyItem] {
        let order = loadOrderedLibraryIds()
        guard !order.isEmpty else { return input }
        var rankMap: [String: Int] = [:]
        for (i, id) in order.enumerated() {
            rankMap[id] = i
        }
        return input.enumerated().sorted { lhs, rhs in
            let r1 = rankMap[lhs.element.Id] ?? (10_000 + lhs.offset)
            let r2 = rankMap[rhs.element.Id] ?? (10_000 + rhs.offset)
            return r1 < r2
        }.map(\.element)
    }

    func toggleLibraryVisibility(_ libId: String) {
        guard let key = hiddenLibrariesKey else { return }
        var hidden = loadHiddenLibraryIds()
        let becameVisible: Bool
        if hidden.contains(libId) {
            hidden.remove(libId)
            becameVisible = true
        } else {
            hidden.insert(libId)
            becameVisible = false
        }
        defaults.set(Array(hidden), forKey: key)
        libraryPrefsRevision &+= 1

        if !becameVisible {
            librarySections.removeAll { $0.library.Id == libId }
            if visibleLibraries.isEmpty {
                latestMovies = []
                latestShows = []
            }
            if let pid = activeProfileId {
                persistCurrentHomeSnapshot(for: pid)
            }
        } else {
            Task { await fetchHomeContent(force: true) }
        }
    }

    func moveLibrary(libId: String, offset: Int) {
        guard let key = orderedLibrariesKey else { return }
        var ids = orderedAllLibraries.map(\.Id)
        guard let idx = ids.firstIndex(of: libId) else { return }
        let target = min(max(idx + offset, 0), ids.count - 1)
        guard target != idx else { return }
        ids.remove(at: idx)
        ids.insert(libId, at: target)
        defaults.set(ids, forKey: key)
        libraryPrefsRevision &+= 1
        reorderLoadedSections(using: ids)
    }

    func moveLibraryToTop(libId: String) {
        guard let key = orderedLibrariesKey else { return }
        var ids = orderedAllLibraries.map(\.Id)
        guard let idx = ids.firstIndex(of: libId), idx > 0 else { return }
        ids.remove(at: idx)
        ids.insert(libId, at: 0)
        defaults.set(ids, forKey: key)
        libraryPrefsRevision &+= 1
        Task { await fetchHomeContent(force: true) }
    }

    func resetLibraryDisplayPreferences() {
        if let key = hiddenLibrariesKey { defaults.removeObject(forKey: key) }
        if let key = orderedLibrariesKey { defaults.removeObject(forKey: key) }
        libraryPrefsRevision &+= 1
        Task { await fetchHomeContent(force: true) }
    }

    private func reorderLoadedSections(using orderedIds: [String]) {
        var rank: [String: Int] = [:]
        for (i, id) in orderedIds.enumerated() { rank[id] = i }
        librarySections.sort { (rank[$0.library.Id] ?? 999) < (rank[$1.library.Id] ?? 999) }
    }
}
