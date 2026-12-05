import DiskCareCore
import SwiftUI

/// The Overview's "space you can clean" map: one glass tile per repository, cache and kind of Docker data,
/// area = bytes. Built off the main thread once per report change (`SpaceMap.build`); the view only scales
/// the normalized rectangles to its width.
struct SpaceMap: Sendable, Equatable {
    enum Category: Sendable, Equatable { case projects, caches, docker }

    /// Where a tile leads.
    enum Target: Sendable, Equatable {
        /// The Projects page, with this repository card expanded when there is one.
        case projects(String?)
        case caches
        case docker
    }

    struct Tile: Identifiable, Sendable, Equatable {
        let id: String
        let category: Category
        let title: String
        let bytes: Int64
        /// "5 worktrees · 3 stale" (projects with worktrees).
        let detail: String?
        /// Re-created automatically: "✦ Safe".
        let isSafe: Bool
        /// Growth of an abnormal item this tile stands for.
        let abnormalDelta: Int64?
        let target: Target
        /// Position in the map, as fractions of its width and height.
        let rect: CGRect
        /// 0 = largest of its category: the larger ones are a little brighter.
        let rank: Int
    }

    var tiles: [Tile] = []
    var totalBytes: Int64 = 0
    /// Abnormal rows no tile stands for (unknown source, app data, a small repository…): listed under the hero.
    var uncoveredAbnormalIDs: Set<String> = []

    /// Width / height the layout is computed for; the view stretches it to its own width (areas stay
    /// proportional to bytes).
    static let aspect: CGFloat = 3.2

    // MARK: Inputs

    struct Abnormal: Sendable {
        let id: String
        let delta: Int64
        let item: GrowthFeedItem?
    }

    /// Only what DiskCare can clean: build folders (worktrees' included), cleanable caches (no report-only
    /// ones) and Docker's reclaimable space.
    struct Inputs: Sendable {
        let groups: [RepositoryGroup]
        let staleCounts: [String: Int]
        /// Repositories without worktrees and their build folders' size (0 ones too: abnormal items map to them).
        let plain: [(path: String, bytes: Int64)]
        /// Build folders outside any repository.
        let looseBytes: Int64
        let caches: [(id: String, title: String, bytes: Int64, safe: Bool)]
        let docker: [(category: DockerCategory, bytes: Int64)]
        let abnormal: [Abnormal]
    }

    /// What the map is built from, gathered on the main thread (cheap: sizes and ids only).
    @MainActor
    static func inputs(_ model: AppModel) -> Inputs {
        let projects = model.projects
        let grouped = Set(projects.repositories.flatMap { $0.worktrees.map(\.path) })
        let repositories = (model.report?.workspaces ?? []).filter { $0.kind == .repository && !grouped.contains($0.path) }
        let paths = repositories.map(\.path)
        let plain = repositories.filter { workspace in !paths.contains { workspace.path.hasPrefix($0 + "/") } }
            .map { (path: $0.path, bytes: $0.artifactBytes) }
        // As the Caches page counts them: the whole cache when it is safe, else its recommended parts.
        let cacheEntries = (model.caches.report?.entries ?? []).filter { $0.id != AppModel.appDataEntryID && $0.tier != .reportOnly }
            .map { entry in
                let bytes = entry.tier == .safe && entry.isCleanable ? entry.bytes : entry.recommendedItems.filter(\.isCleanable).reduce(0) { $0 + $1.bytes }
                return (id: entry.id, title: entry.title, bytes: bytes, safe: entry.tier == .safe)
            }
            .filter { $0.bytes > 0 }
        let docker = (model.dockerReport.map { $0.available ? $0.categories : [] } ?? []).filter { $0.reclaimableBytes > 0 }
            .map { (category: $0.category, bytes: $0.reclaimableBytes) }
        let idleDays = model.settings.idleDays
        return Inputs(
            groups: projects.repositories,
            staleCounts: Dictionary(projects.repositories.map { ($0.mainPath, $0.staleWorktrees(idleDays: idleDays).count) }, uniquingKeysWith: { a, _ in a }),
            plain: plain, looseBytes: projects.looseBuilds.reduce(0) { $0 + $1.bytes }, caches: cacheEntries, docker: docker,
            abnormal: model.abnormalRows.map { Abnormal(id: $0.id, delta: $0.delta, item: $0.item) }
        )
    }

    // MARK: Building

    static func build(_ inputs: Inputs) -> SpaceMap {
        var abnormalByTile: [String: Int64] = [:]
        /// Abnormal row id → the tile it belongs to.
        var tileOf: [String: String] = [:]
        func mark(_ tileID: String, _ abnormal: Abnormal) {
            abnormalByTile[tileID, default: 0] += abnormal.delta
            tileOf[abnormal.id] = tileID
        }
        // Which tile each abnormal item belongs to.
        for abnormal in inputs.abnormal {
            guard let item = abnormal.item else { continue }
            switch item.kind {
            case .repository:
                if let main = item.repository?.mainPath { mark("repo:" + main, abnormal) }
            case .artifact, .worktree, .otherProjectFiles:
                guard let path = item.path else { continue }
                if let group = inputs.groups.first(where: { $0.worktree(containing: path) != nil }) {
                    mark("repo:" + group.mainPath, abnormal)
                } else if let repo = inputs.plain.first(where: { path == $0.path || path.hasPrefix($0.path + "/") }) {
                    mark("repo:" + repo.path, abnormal)
                }
            case .cache:
                if item.id.hasPrefix("cache:") { mark(item.id, abnormal) }
            case .dockerImage, .dockerImages:
                mark("docker:images", abnormal)
            case .dockerVolume:
                mark("docker:volumes", abnormal)
            case .dockerBuildCache:
                mark("docker:buildCache", abnormal)
            case .dockerContainers:
                mark("docker:containers", abnormal)
            default:
                continue
            }
        }

        struct Item {
            let id: String
            let title: String
            let bytes: Int64
            let detail: String?
            let safe: Bool
            let target: Target
        }

        // Each category's largest items, the abnormal ones always (even with nothing to clean), and one tile
        // for the rest. Items with nothing to clean are left out.
        func pick(_ items: [Item], limit: Int, mapTotal: Int64, rest: (Int, Int64) -> Item) -> [Item] {
            let sorted = items.filter { $0.bytes > 0 || abnormalByTile[$0.id] != nil }.sorted { $0.bytes > $1.bytes }
            let total = sorted.reduce(Int64(0)) { $0 + $1.bytes }
            var shown: [Item] = []
            for item in sorted {
                let big = shown.count < limit && Double(item.bytes) >= Double(mapTotal) * 0.012
                if big || abnormalByTile[item.id] != nil { shown.append(item) }
            }
            let shownIDs = Set(shown.map(\.id))
            let others = sorted.filter { !shownIDs.contains($0.id) }
            let remaining = max(0, total - shown.reduce(0) { $0 + $1.bytes })
            if remaining > 0 {
                shown.append(rest(others.count, remaining))
            }
            return shown
        }

        let groupPaths = Set(inputs.groups.map(\.mainPath))
        let projectItems = inputs.groups.map { group in
            let stale = inputs.staleCounts[group.mainPath] ?? 0
            let detail = L("\(group.linkedCount) worktrees", "\(group.linkedCount) worktree") + (stale > 0 ? L(" · \(stale) stale", " · \(stale) cũ") : "")
            return Item(id: "repo:" + group.mainPath, title: group.name, bytes: group.artifactBytes, detail: detail, safe: false, target: .projects(group.id))
        } + inputs.plain.filter { !groupPaths.contains($0.path) }.map {
            Item(id: "repo:" + $0.path, title: ($0.path as NSString).lastPathComponent, bytes: $0.bytes, detail: nil, safe: false, target: .projects($0.path))
        } + (inputs.looseBytes > 0 ? [Item(id: "repo:loose", title: L("Outside repositories", "Ngoài kho git"), bytes: inputs.looseBytes,
                                            detail: nil, safe: false, target: .projects(BuildCardData.looseID))] : [])
        let projectTotal = projectItems.reduce(Int64(0)) { $0 + $1.bytes }
        let cacheTotal = inputs.caches.reduce(Int64(0)) { $0 + $1.bytes }
        let dockerTotal = inputs.docker.reduce(Int64(0)) { $0 + $1.bytes }
        let mapTotal = projectTotal + cacheTotal + dockerTotal
        guard mapTotal > 0 else { return SpaceMap(uncoveredAbnormalIDs: Set(inputs.abnormal.map(\.id))) }

        let projects = pick(projectItems, limit: 6, mapTotal: mapTotal) { count, bytes in
            Item(id: "repo:other", title: count > 0 ? L("\(count) other repositories", "\(count) kho git khác") : L("Other project files", "File dự án khác"),
                 bytes: bytes, detail: nil, safe: false, target: .projects(nil))
        }
        let caches = pick(inputs.caches.map { Item(id: "cache:" + $0.id, title: $0.title, bytes: $0.bytes, detail: nil, safe: $0.safe, target: .caches) },
                          limit: 4, mapTotal: mapTotal) { count, bytes in
            Item(id: "cache:other", title: L("\(count) others", "\(count) mục khác"), bytes: bytes, detail: nil, safe: false, target: .caches)
        }
        let docker = inputs.docker.map { entry in
            Item(id: "docker:" + entry.category.rawValue, title: entry.category.localizedTitle, bytes: entry.bytes, detail: nil,
                 safe: entry.category == .buildCache, target: .docker)
        }

        // Categories first (in a fixed order), then each category's items inside its rectangle.
        let area = CGRect(x: 0, y: 0, width: aspect, height: 1)
        // Laid out by reclaimable bytes; an abnormal item with little to clean still gets a visible tile.
        let minimum = Double(mapTotal) * 0.015
        func layoutSize(_ item: Item) -> Double { abnormalByTile[item.id] != nil ? max(Double(item.bytes), minimum) : Double(item.bytes) }
        let all: [(Category, [Item])] = [(.projects, projects), (.caches, caches), (.docker, docker)]
        let groups: [(Category, [Item])] = all.map { group in (group.0, group.1.filter { layoutSize($0) > 0 }) }.filter { !$0.1.isEmpty }
        let categoryRects = Treemap.squarify(groups.map { $0.1.reduce(0) { $0 + layoutSize($1) } }, in: area)
        var tiles: [Tile] = []
        for (index, (category, items)) in groups.enumerated() {
            let sorted = items.sorted { layoutSize($0) > layoutSize($1) }
            let rects = Treemap.squarify(sorted.map(layoutSize), in: categoryRects[index])
            for (rank, (item, rect)) in zip(sorted, rects).enumerated() {
                tiles.append(Tile(
                    id: item.id, category: category, title: item.title, bytes: item.bytes, detail: item.detail, isSafe: item.safe,
                    abnormalDelta: abnormalByTile[item.id], target: item.target,
                    rect: CGRect(x: rect.minX / aspect, y: rect.minY, width: rect.width / aspect, height: rect.height), rank: rank
                ))
            }
        }
        // Listed under the hero: abnormal rows without a tile of their own.
        let tileIDs = Set(tiles.map(\.id))
        let uncovered = Set(inputs.abnormal.filter { tileOf[$0.id].map { !tileIDs.contains($0) } ?? true }.map(\.id))
        return SpaceMap(tiles: tiles, totalBytes: mapTotal, uncoveredAbnormalIDs: uncovered)
    }
}

extension DockerCategory {
    var localizedTitle: String {
        switch self {
        case .images: L("Images", "Image")
        case .containers: L("Containers", "Container")
        case .volumes: L("Volumes", "Volume")
        case .buildCache: L("Build cache", "Build cache")
        }
    }
}

// MARK: View

/// The map: glass tiles scaled to the width; the abnormal ones pulse.
struct SpaceMapView: View {
    let model: AppModel
    let map: SpaceMap
    var height: CGFloat = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(L("Space you can clean", "Bản đồ dung lượng dọn được"))
                    .font(Theme.font(11, .bold)).tracking(0.9).textCase(.uppercase)
                    .foregroundStyle(Theme.primary)
                    .accessibilityAddTraits(.isHeader)
                Text(ByteFormat.string(map.totalBytes) + L(" · area = space you can clean · click a tile to open it", " · diện tích = dung lượng dọn được · bấm ô để mở"))
                    .font(Theme.font(11)).foregroundStyle(Theme.mutedForeground)
            }
            GeometryReader { geometry in
                let size = geometry.size
                ZStack(alignment: .topLeading) {
                    ForEach(map.tiles) { tile in
                        let frame = CGRect(x: tile.rect.minX * size.width, y: tile.rect.minY * size.height,
                                           width: tile.rect.width * size.width, height: tile.rect.height * size.height)
                        SpaceTileView(model: model, tile: tile, size: frame.size)
                            .padding(3)
                            .frame(width: frame.width, height: frame.height)
                            .offset(x: frame.minX, y: frame.minY)
                    }
                }
            }
            .frame(height: height)
        }
    }
}

private struct SpaceTileView: View {
    let model: AppModel
    let tile: SpaceMap.Tile
    /// Outer size (before the 3 pt gap).
    let size: CGSize

    var body: some View {
        let inner = CGSize(width: size.width - 6, height: size.height - 6)
        let large = inner.width >= 150 && inner.height >= 80
        let radius: CGFloat = inner.width < 90 || inner.height < 60 ? 9 : 12
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        Button {
            open()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                if inner.height >= 30, inner.width >= 44 {
                    HStack(alignment: .center, spacing: 6) {
                        Text(tile.title)
                            .font(Theme.font(large ? (tile.abnormalDelta != nil ? 17 : 14) : 11, tile.abnormalDelta != nil ? .heavy : .bold))
                            .lineLimit(1).truncationMode(.middle)
                        if let delta = tile.abnormalDelta, inner.width >= 120 {
                            Spacer(minLength: 4)
                            Text("▲ " + signedBytes(delta))
                                .font(Theme.font(11, .heavy))
                                .foregroundStyle(Color(nsColor: NSColor(hex: 0x1F0E00)))
                                .padding(.horizontal, 8).padding(.vertical, 2)
                                .background(Theme.abnormal, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .fixedSize()
                        }
                    }
                    Text(sizeLine(large: large, width: inner.width))
                        .font(Theme.mono(large ? 12 : 11))
                        .foregroundStyle(tint.opacity(0.9))
                        .lineLimit(1)
                    if tile.isSafe, inner.height >= 70, inner.width >= 80 {
                        Text("✦ " + L("Safe", "An toàn"))
                            .font(Theme.font(large ? 10 : 9, .bold)).textCase(.uppercase)
                            .foregroundStyle(Theme.success)
                            .padding(.horizontal, 7).padding(.vertical, 2)
                            .background(Theme.successSoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .padding(.top, 6)
                    }
                }
            }
            .padding(inner.width < 90 ? 7 : 12)
            .frame(width: max(0, inner.width), height: max(0, inner.height), alignment: .topLeading)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(tile.abnormalDelta != nil ? Theme.abnormal.opacity(0.9) : tint.opacity(0.32), lineWidth: tile.abnormalDelta != nil ? 1.5 : 1))
            .overlay {
                if tile.abnormalDelta != nil {
                    // The glow that grows and fades: a Core Animation layer, idle when the window is not shown.
                    AmbientLayer(content: .border(Theme.abnormal, width: 2, cornerRadius: radius), animation: .pulse(period: 2.4))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help("\(tile.title) · \(sizeText)")
        .accessibilityLabel("\(tile.title), \(sizeText)" + (tile.abnormalDelta.map { L(", grew \(signedBytes($0))", ", tăng \(signedBytes($0))") } ?? ""))
    }

    private var tint: Color {
        switch tile.category {
        case .projects: Theme.projects
        case .caches: Theme.caches
        case .docker: Theme.docker
        }
    }

    private var fill: LinearGradient {
        let strength = max(0.12, 0.40 - Double(tile.rank) * 0.06)
        let colors: [Color] = tile.abnormalDelta != nil
            ? [Theme.abnormal.opacity(0.32), tint.opacity(0.22)]
            : [tint.opacity(strength), tint.opacity(strength * 0.4)]
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    /// "3 GB build" on a repository: its build folders, not the whole repository its Projects card totals.
    private var sizeText: String {
        let bytes = ByteFormat.string(tile.bytes)
        return tile.category == .projects ? bytes + L(" build", " build") : bytes
    }

    private func sizeLine(large: Bool, width: CGFloat) -> String {
        guard large, let detail = tile.detail else { return sizeText }
        return sizeText + " · " + detail
    }

    private func open() {
        switch tile.target {
        case .projects(let key): model.showProjects(focus: key)
        case .caches: model.selectedSection = .caches
        case .docker: model.selectedSection = .docker
        }
    }
}
