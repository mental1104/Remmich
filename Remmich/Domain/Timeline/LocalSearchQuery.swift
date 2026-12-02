import Foundation

/// Bound SQLite conditions over a fully accepted local search snapshot. Text is literal, case insensitive.
nonisolated struct LocalSearchSQL {
    let predicate: String
    let arguments: [String]

    init(_ query: NativeSearchQuery, tagPaths _: [String: String]) throws {
        var conditions = ["json_extract(doc,'$.visibility') = ?", "coalesce(json_extract(doc,'$.isTrashed'),1) = 0"]
        var values = [query.archivedOnly ? "archive" : "timeline"]
        func add(_ sql: String, _ args: [String] = []) {
            conditions.append(sql); values += args
        }
        func exif(_ key: String) -> String {
            "json_extract(doc,'$.exifInfo.\(key)')"
        }
        func literal(_ value: String) -> String {
            "%" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") + "%"
        }
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.queryAssetID != nil {
            add("0")
        } else if !text.isEmpty {
            let fields: [String] = switch query.mode {
            case .fileName: ["json_extract(doc,'$.originalFileName')"]
            case .description: [exif("description")]
            case .fullPath: ["json_extract(doc,'$.originalPath')"]
            case .ocr: ["ocr"]
            case .smart: ["json_extract(doc,'$.originalFileName')", exif("description"), "json_extract(doc,'$.originalPath')", "ocr"]
            }
            add("(" + fields.map { "\($0) LIKE ? ESCAPE '\\'" }.joined(separator: " OR ") + ")", fields.map { _ in literal(text) })
        }
        if query.media != .all {
            add("json_extract(doc,'$.type') = ?", [query.media == .image ? "IMAGE" : "VIDEO"])
        }
        if query.favoritesOnly {
            add("json_extract(doc,'$.isFavorite') = 1")
        }
        for (field, value) in [("country", query.country), ("state", query.state), ("city", query.city), ("make", query.cameraMake), ("model", query.cameraModel), ("lensModel", query.lensModel)] where !value.isEmpty {
            add("\(exif(field)) = ? COLLATE NOCASE", [value])
        }
        if !query.deviceModels.isEmpty {
            add("(" + query.deviceModels.map { _ in "\(exif("model")) = ? COLLATE NOCASE" }.joined(separator: " OR ") + ")", query.deviceModels)
        }
        switch query.rating {
        case .any: break
        case .unrated: add("\(exif("rating")) IS NULL")
        case let .stars(value):
            guard (0 ... 5).contains(value) else { throw NativeSearchError.invalidQuery }
            add("\(exif("rating")) = CAST(? AS INTEGER)", [String(value)])
        }
        switch query.tags {
        case .any: break
        case .untagged: add("NOT EXISTS (SELECT 1 FROM relations t WHERE t.asset=assets.id AND t.kind='tag')")
        case let .anyOf(ids):
            guard !ids.isEmpty, ids.allSatisfy(NativeSearchTagFilter.isValidID) else { throw NativeSearchError.invalidQuery }
            add("EXISTS (SELECT 1 FROM relations t WHERE t.asset=assets.id AND t.kind='tag' AND t.text IN (" + ids.map { _ in "?" }.joined(separator: ",") + "))", ids.map { $0.lowercased() })
        }
        if !query.personIDs.isEmpty {
            guard query.personIDs.allSatisfy({ UUID(uuidString: $0) != nil }) else { throw NativeSearchError.invalidQuery }
            add("EXISTS (SELECT 1 FROM json_each(doc,'$.people') p WHERE json_extract(p.value,'$.id') IN (" + query.personIDs.map { _ in "?" }.joined(separator: ",") + "))", query.personIDs)
        }
        if let has = query.hasAlbums {
            add(has ? "albumCount > 0" : "albumCount = 0")
        }
        let width = "coalesce(json_extract(doc,'$.width'),\(exif("exifImageWidth")))"
        let height = "coalesce(json_extract(doc,'$.height'),\(exif("exifImageHeight")))"
        if let orientation = query.orientation {
            add("\(width) \(orientation == .landscape ? ">" : "<") \(height)")
        }
        for condition in query.exifConditions {
            guard condition.value.isFinite, condition.value >= 0 else { throw NativeSearchError.invalidQuery }
            let field = condition.field == .exposureTime ? "exposureSeconds" : exif(condition.field.rawValue)
            let operation = switch condition.comparison { case .equal: "="; case .greaterThan: ">"; case .atLeast: ">="; case .lessThan: "<"; case .atMost: "<=" }
            add("\(field) \(operation) CAST(? AS REAL)", [String(condition.value)])
        }
        func dimensions(_ w: Int, _ h: Int) -> String {
            "((\(width)=\(w) AND \(height)=\(h)) OR (\(width)=\(h) AND \(height)=\(w)))"
        }
        if let resolution = query.resolution {
            let resolutionSQL = switch resolution { case .hd: dimensions(1280, 720); case .fullHD: dimensions(1920, 1080); case .twoK: dimensions(2560, 1440); case .fourK: "(" + dimensions(3840, 2160) + " OR " + dimensions(4096, 2160) + ")" }
            add(resolutionSQL)
        }
        let image = "json_extract(doc,'$.type')='IMAGE'", video = "json_extract(doc,'$.type')='VIDEO'"
        let filename = "lower(json_extract(doc,'$.originalFileName'))"
        if query.panoramasOnly {
            add("((\(image) AND \(filename) LIKE '%.insp') OR (\(video) AND \(filename) LIKE '%.insv') OR upper(\(exif("projectionType")))='EQUIRECTANGULAR' OR (coalesce(\(exif("projectionType")),'')='' AND \(image) AND (\(filename) LIKE '%.jpg' OR \(filename) LIKE '%.jpeg') AND \(exif("make"))='Arashi Vision' AND \(exif("model"))='Insta360 X5' AND \(exif("exifImageWidth"))=11904 AND \(exif("exifImageHeight"))=5952))")
        }
        if let category = query.mediaCategory {
            switch category {
            case .phoneVideo:
                add("\(video) AND \(width)>0 AND \(height)>0 AND (\(width)*9=\(height)*16 OR \(width)*16=\(height)*9 OR \(width)*3=\(height)*4 OR \(width)*4=\(height)*3) AND (trim(\(exif("make"))) LIKE 'Apple%' OR trim(\(exif("model"))) LIKE 'Apple%')")
            case .screenshot: add("\(image) AND \(width)=1179 AND \(height)=2556")
            case .deltaScreenshot: add("\(image) AND \(width)=1680 AND \(height)=1120")
            case .steamScreenshot: add("\(image) AND \(width)=2560 AND \(height)=1440")
            case .nintendo3dsScreenshot: add("\(image) AND \(width)=400 AND \(height)=240")
            case .switchScreenshot:
                add("\(image) AND ((\(width)=1280 AND \(height)=720) OR (\(width)=1920 AND \(height)=1080)) AND (trim(\(exif("make")))='Nintendo co., ltd' COLLATE NOCASE OR trim(\(exif("model")))='Nintendo co., ltd' COLLATE NOCASE)")
            }
        }
        func boundary(_ date: Date, end: Bool) throws -> Double {
            var local = Calendar(identifier: .gregorian); local.timeZone = query.timeZone
            var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let start = utc.date(from: local.dateComponents([.year, .month, .day], from: date)) else { throw NativeSearchError.invalidQuery }
            return start.timeIntervalSince1970 + (end ? 86400 - 0.001 : 0)
        }
        if let after = query.takenAfter {
            try add("captureWall >= CAST(? AS REAL)", [String(boundary(after, end: false))])
        }
        if let before = query.takenBefore {
            try add("captureWall <= CAST(? AS REAL)", [String(boundary(before, end: true))])
        }
        predicate = conditions.joined(separator: " AND "); arguments = values
    }
}
