import Foundation

/// A pull request that isn't in the list: one the user opened, or one that asks for their review.
struct FoundPR: Codable, Equatable {
    var key: String
    var url: String
    var repo: String
    var number: Int
    var host: String
    var title: String
    var author: String
    /// When it was opened or, for a review on GitHub, when it was asked for.
    var since: Date?
    var draft = false
    /// Reviews only: the user asked for changes, so it is the author's turn.
    var changesAsked = false

    /// nil when the link isn't a pull request on the server that was asked.
    init?(link: String?, host: String, title: String?, author: String?, since: Date?, draft: Bool = false, changesAsked: Bool = false) {
        guard let link = link.flatMap({ PRLink.find(in: $0).first }), link.host == host else { return nil }
        key = link.key; url = link.url; repo = link.repo; number = link.number
        self.host = host
        self.title = title ?? "Untitled"
        self.author = author ?? ""
        self.since = since
        self.draft = draft
        self.changesAsked = changesAsked
    }
}

/// What to look for. Bitbucket Cloud has to be asked per workspace. The repositories are for workspaces that refuse.
struct Search {
    var mine = true, reviews = true
    var workspaces: [String] = []
    var repos: [String] = []
    /// Bitbucket Data Center only.
    var contextPath = ""
}
struct Findings {
    var mine: [FoundPR] = []
    var reviews: [FoundPR] = []
    /// Bitbucket workspaces where reviews could only be asked for repository by repository.
    var limited: Set<String> = []
}

/// Finds the user's pull requests on every connected server. It has its own file, which only the app uses.
final class Discovery {
    struct Saved: Codable {
        var mine: [FoundPR] = []
        var reviews: [FoundPR] = []
        /// Never offered again: ones that were in the list, or that the user ignored.
        var known: Set<String> = []
        var hidden: Set<String> = []
        /// Bitbucket repositories to check besides those in the list.
        var repos: [String] = []
        /// Servers whose reviews were read before. The first answer never notifies.
        var checked: Set<String> = []
        /// Bitbucket workspaces to look in, also when nothing from them is in the list. Optional, because older files lack it.
        var workspaces: Set<String>?
    }
    struct Problem: Codable, Equatable { var host: String; var text: String; var needsScope: Bool }

    private let file: URL
    private(set) var saved = Saved()
    private(set) var problems: [Problem] = []
    private(set) var checkedAt: Date?
    private(set) var limited: Set<String> = []

    init(directory: URL) {
        file = directory.appendingPathComponent("found.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        if let data = try? Data(contentsOf: file), let old = try? decoder.decode(Saved.self, from: data) { saved = old }
    }

    // MARK: What the page shows

    var new: [FoundPR] { saved.mine.filter { !saved.known.contains($0.key) }.sorted { ($0.since ?? .distantPast) > ($1.since ?? .distantPast) } }
    /// Longest waiting first.
    var reviews: [FoundPR] { saved.reviews.filter { !saved.hidden.contains($0.key) }.sorted { ($0.since ?? .distantPast) < ($1.since ?? .distantPast) } }
    var waiting: [FoundPR] { reviews.filter { !$0.changesAsked } }

    // MARK: What the user does

    func ignore(_ keys: [String]) { change { $0.known.formUnion(keys) } }
    func offerAgain(_ keys: [String]) { change { $0.known.subtract(keys) } }
    func hide(_ keys: [String]) { change { $0.hidden.formUnion(keys) } }
    func unhide(_ keys: [String]) { change { $0.hidden.subtract(keys) } }
    /// Whatever is in the list now isn't offered again after the user takes it out.
    func remember(_ keys: [String]) {
        let workspaces = Set(keys.compactMap(Self.workspace(ofKey:)))
        if saved.known.isSuperset(of: keys), (saved.workspaces ?? []).isSuperset(of: workspaces) { return }
        change { $0.known.formUnion(keys); $0.workspaces = ($0.workspaces ?? []).union(workspaces) }
    }
    /// The repository matters only if its workspace can't be asked as a whole.
    func add(_ place: (workspace: String, repo: String?)) {
        change {
            $0.workspaces = ($0.workspaces ?? []).union([place.workspace])
            if let repo = place.repo, !$0.repos.contains(repo) { $0.repos.append(repo); $0.repos.sort() }
        }
    }
    func removeWorkspace(_ name: String) {
        change { $0.workspaces?.remove(name); $0.repos.removeAll { $0.hasPrefix(name + "/") } }
    }
    func removeRepo(_ repo: String) { change { $0.repos.removeAll { $0 == repo } } }

    private func change(_ body: (inout Saved) -> Void) {
        body(&saved)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(saved).write(to: file, options: .atomic)
    }

    static func workspace(ofKey key: String) -> String? {
        let parts = key.split(separator: "/")
        return parts.count > 2 && parts[0] == "bitbucket.org" ? parts[1].lowercased() : nil
    }

    /// A workspace, from its own link or name or from the link of one of its repositories.
    static func place(in text: String) -> (workspace: String, repo: String?)? {
        if let repo = repo(in: text), let name = repo.split(separator: "/").first { return (String(name), repo.hasSuffix("/workspace") ? nil : repo) }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let found = try? NSRegularExpression(pattern: "^(?:(?:https?://)?(?:www\\.)?bitbucket\\.org/)?([a-z0-9_-]+)/?$")
            .firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)), let name = Range(found.range(at: 1), in: clean) else { return nil }
        return (String(clean[name]), nil)
    }

    /// "workspace/repo" from a Bitbucket link, or typed like that.
    static func repo(in text: String) -> String? {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let part = "([a-z0-9_.{}%-]+)"
        for pattern in ["^(?:https?://)?(?:www\\.)?bitbucket\\.org/\(part)/\(part)(?:[/?#].*)?$", "^\(part)/\(part)$"] {
            guard let found = try? NSRegularExpression(pattern: pattern).firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
                  let a = Range(found.range(at: 1), in: clean), let b = Range(found.range(at: 2), in: clean) else { continue }
            if clean[a].contains(".") { return nil }   // another website, not a workspace
            return "\(clean[a])/\(clean[b].hasSuffix(".git") ? String(clean[b].dropLast(4)) : String(clean[b]))"
        }
        return nil
    }

    // MARK: Looking

    /// Every workspace and repository in the list, and the ones added in Settings.
    func search(for state: AppState, host: String, mine: Bool, reviews: Bool) -> Search {
        let here = state.prs.filter { $0.host == host }
        let repos = host == "bitbucket.org" ? Set(here.map { $0.repo.lowercased() }).union(saved.repos).sorted() : []
        let workspaces = Set(repos.compactMap { $0.split(separator: "/").first.map(String.init) }).union(host == "bitbucket.org" ? saved.workspaces ?? [] : [])
        return Search(mine: mine, reviews: reviews, workspaces: workspaces.sorted(),
                      repos: repos, contextPath: here.first.flatMap { PRLink.find(in: $0.url).first?.contextPath } ?? "")
    }

    static let usualInterval: TimeInterval = 300

    /// As often as the user wants. When repositories have to be asked one by one it can be less often, to stay under 300
    /// requests an hour and leave the rest of Bitbucket's limit for the pull requests in the list.
    func interval(for searches: [Search], wanted: TimeInterval) -> TimeInterval {
        let requests = searches.map { search in
            1 + search.workspaces.count * 2 + search.repos.filter { limited.contains(String($0.split(separator: "/").first ?? "")) }.count
        }
        return max(60, wanted, Double(requests.max() ?? 0) * 3600 / 300)
    }

    /// Takes in the answers and returns the pull requests that newly ask for a review.
    /// A server that couldn't be reached keeps what was found before. Servers that aren't in `results` are forgotten.
    func take(_ results: [String: Result<Findings, ServiceError>], services: [String: Service], tracked: Set<String>, reviewsOn: Bool) -> [FoundPR] {
        var asked: [FoundPR] = []
        if case .success(let found)? = results["bitbucket.org"] { limited = found.limited }
        change { s in
            s.mine.removeAll { results[$0.host] == nil }
            s.reviews.removeAll { results[$0.host] == nil }
            s.checked.formIntersection(results.keys)
            for (host, result) in results {
                guard case .success(let found) = result else { continue }
                let before = Set(s.reviews.filter { !$0.changesAsked }.map(\.key))
                if reviewsOn, s.checked.contains(host) {
                    asked += found.reviews.filter { !$0.changesAsked && !before.contains($0.key) && !s.hidden.contains($0.key) }
                }
                s.mine.removeAll { $0.host == host }
                s.mine += found.mine
                s.reviews.removeAll { $0.host == host }
                s.reviews += found.reviews
                if reviewsOn { s.checked.insert(host) } else { s.checked.remove(host) }
                // Forget the choices about pull requests that are no longer open.
                let mine = Set(found.mine.map(\.key)), reviews = Set(found.reviews.map(\.key))
                s.known = s.known.filter { !$0.hasPrefix(host + "/") || mine.contains($0) || tracked.contains($0) }
                s.hidden = s.hidden.filter { !$0.hasPrefix(host + "/") || reviews.contains($0) }
            }
        }
        problems = results.sorted { $0.key < $1.key }.compactMap { host, result in
            guard case .failure(let error) = result else { return nil }
            if case .needsUserScope = error { return Problem(host: host, text: error.message(.bitbucket), needsScope: true) }
            return Problem(host: host, text: error.message(services[host] ?? .bitbucket), needsScope: false)
        }
        checkedAt = Date()
        return asked
    }

    static func events(for asked: [FoundPR]) -> [ChangeEvent] {
        if asked.count > 3 {
            return [ChangeEvent(key: "pr2bar", url: "", title: "\(asked.count) pull requests need your review", subtitle: "",
                                body: asked.prefix(3).map(\.title).joined(separator: "\n"))]
        }
        return asked.map { pr in
            ChangeEvent(key: pr.key, url: pr.url, title: "Review requested", subtitle: "\(pr.repo.split(separator: "/").last ?? "") #\(pr.number)",
                        body: pr.author.isEmpty ? pr.title : "\(pr.title)\nBy \(pr.author)")
        }
    }
}

/// Bitbucket writes 2026-01-02T10:00:00.123456+00:00 and GitHub 2026-01-02T10:00:00Z. Both are in UTC.
func serviceDate(_ text: String?) -> Date? {
    guard let text, text.count >= 19 else { return nil }
    return ISO8601DateFormatter().date(from: text.prefix(19) + "Z")
}
