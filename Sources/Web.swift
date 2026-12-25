import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

struct Response {
    var status = "200 OK"
    var type = "text/plain; charset=utf-8"
    var body = Data()
    var cache = "no-store"

    static func error(_ status: String, _ message: String? = nil) -> Response {
        Response(status: status, body: Data((message ?? status).utf8))
    }

    static func json(_ value: some Encodable) -> Response {
        guard let body = try? JSONEncoder().encode(value) else { return .error("500 Internal Server Error") }
        return Response(type: "application/json", body: body)
    }
}

/// Routes over a library. `POST /api/delete` is the only one that changes the library.
final class Routes {
    private struct Item: Encodable {
        let id: String
        let taken: Double?
        let favorite: Bool
        var distance: Float?
    }
    private struct Page: Encodable {
        let total: Int
        let photos: [Item]
    }
    private struct Similar: Encodable {
        let seed: Item
        let matches: [Item]
    }

    private struct Duplicates: Encodable {
        /// Days, each a list of groups of photos.
        let days: [[[Item]]]
    }

    private struct DeleteRequest: Decodable {
        let ids: [String]
        let keep: String?
    }
    private struct Rescanned: Encodable {
        let added: Int
        let removed: Int
    }
    private struct Deleted: Encodable {
        let deleted: [String]
        let warning: String?
        let keeperIsFavorite: Bool
    }

    private let library: Library
    private let store: FeatureStore
    private let indexer: Indexer
    private let page: Data
    private let hosts: Set<String>
    /// Only the served page knows it, so other web sites cannot forge a POST.
    private let token = UUID().uuidString
    /// Guards `photos` and `positions`.
    private let lock = NSLock()
    /// Serialises deletions and rescans; held while the macOS dialog is open.
    private let changes = NSLock()
    private var photos: [Photo]
    private var positions: [String: Int]

    init(library: Library, photos: [Photo], store: FeatureStore, indexer: Indexer, page: Data, port: UInt16) {
        self.library = library
        self.store = store
        self.indexer = indexer
        self.page = Data(String(decoding: page, as: UTF8.self).replacingOccurrences(of: "__TOKEN__", with: token).utf8)
        hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        self.photos = photos
        positions = Self.index(photos)
    }

    private static func index(_ photos: [Photo]) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: photos.enumerated().map { ($1.id, $0) })
    }

    private func snapshot() -> (photos: [Photo], positions: [String: Int]) {
        lock.withLock { (photos, positions) }
    }

    func respond(method: String, target: String, headers: [String: String], body: Data) -> Response {
        // Rejecting other Host values stops a web page from reaching the library by DNS rebinding.
        guard hosts.contains(headers["host"] ?? "") else { return .error("403 Forbidden") }
        guard let url = URLComponents(string: "http://localhost" + target) else { return .error("400 Bad Request") }
        if method == "POST", url.path == "/api/delete" || url.path == "/api/rescan" {
            guard headers["x-token"] == token else { return .error("403 Forbidden") }
            return url.path == "/api/delete" ? delete(body) : rescan()
        }
        guard method == "GET" else { return .error("405 Method Not Allowed") }
        let query = Dictionary((url.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })

        switch url.path {
        case "/":
            return Response(type: "text/html; charset=utf-8", body: page)
        case "/api/status":
            return .json(indexer.status)
        case "/api/photos":
            return photos(offset: Int(query["offset"] ?? "") ?? 0, day: query["before"])
        case "/api/similar":
            return similar(to: query["id"] ?? "", minutes: Double(query["minutes"] ?? ""))
        case "/api/duplicates":
            guard let threshold = Float(query["threshold"] ?? "") else { return .error("400 Bad Request") }
            return duplicates(threshold: threshold, day: query["before"])
        case "/thumb":
            guard let id = query["id"], snapshot().positions[id] != nil else { return .error("404 Not Found") }
            return thumbnail(id, size: min(max(Int(query["size"] ?? "") ?? 320, 64), 2048))
        default:
            return .error("404 Not Found")
        }
    }

    private func item(_ photo: Photo, distance: Float? = nil) -> Item {
        Item(id: photo.id, taken: photo.taken?.timeIntervalSince1970, favorite: photo.favorite, distance: distance)
    }

    /// `day` (yyyy-MM-dd, local time) starts the listing at the newest photo taken on or before it.
    private func photos(offset: Int, day: String?) -> Response {
        guard let available = Self.from(day, in: snapshot().photos) else { return .error("400 Bad Request") }
        let slice = available.dropFirst(max(offset, 0)).prefix(200)
        return .json(Page(total: available.count, photos: slice.map { item($0) }))
    }

    /// The photos taken on or before `day`, or all of them without one. Nil if `day` is malformed.
    private static func from(_ day: String?, in photos: [Photo]) -> ArraySlice<Photo>? {
        guard let day, !day.isEmpty else { return photos[...] }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        guard let start = format.date(from: day),
              let end = Calendar.current.date(byAdding: .day, value: 1, to: start)
        else { return nil }
        return photos[(photos.firstIndex { ($0.taken ?? .distantPast) < end } ?? photos.count)...]
    }

    private func duplicates(threshold: Float, day: String?) -> Response {
        guard let slice = Self.from(day, in: snapshot().photos) else { return .error("400 Bad Request") }
        let photos = Array(slice)
        let days = store.groups(in: photos, threshold: threshold)
        return .json(Duplicates(days: days.map { $0.map { $0.map { item(photos[$0]) } } }))
    }

    private func similar(to id: String, minutes: Double?) -> Response {
        let (photos, positions) = snapshot()
        guard let position = positions[id] else { return .error("404 Not Found") }
        let seed = photos[position]
        guard let found = store.neighbours(of: seed, in: photos, within: minutes.map { $0 * 60 })
        else { return .error("409 Conflict") }
        let matches = found.prefix(120).map { item(photos[$0.index], distance: $0.distance) }
        return .json(Similar(seed: item(seed), matches: matches))
    }

    private func delete(_ body: Data) -> Response {
        guard let request = try? JSONDecoder().decode(DeleteRequest.self, from: body) else { return .error("400 Bad Request") }
        return changes.withLock {
            let known = snapshot().positions
            let doomed = Set(request.ids)
            guard !doomed.isEmpty, doomed.count == request.ids.count, doomed.allSatisfy({ known[$0] != nil }),
                  request.keep.map({ known[$0] != nil && !doomed.contains($0) }) ?? true
            else { return .error("409 Conflict", "The list is out of date. Reload the page. Nothing was changed.") }
            do {
                let result = try library.delete(request.ids, keeping: request.keep)
                lock.withLock {
                    if let keep = request.keep, let position = positions[keep] {
                        photos[position].favorite = result.keeperIsFavorite
                    }
                    photos.removeAll { doomed.contains($0.id) }
                    positions = Self.index(photos)
                }
                return .json(Deleted(deleted: request.ids, warning: result.warning, keeperIsFavorite: result.keeperIsFavorite))
            } catch DeleteError.cancelled {
                return .error("409 Conflict", "Cancelled. Nothing was changed.")
            } catch DeleteError.refused(let reason) {
                return .error("409 Conflict", "\(reason) Nothing was changed.")
            } catch {
                return .error("500 Internal Server Error", "Photos could not delete: \(error.localizedDescription)")
            }
        }
    }

    /// Picks up photos added, changed or removed since the last scan.
    private func rescan() -> Response {
        changes.withLock {
            guard indexer.status.finished else {
                return .error("409 Conflict", "Still indexing. Rescan when it finishes.")
            }
            let known = snapshot().positions
            let found = library.scan()
            lock.withLock {
                photos = found
                positions = Self.index(found)
            }
            indexer.start(found)
            let added = found.count { known[$0.id] == nil }
            return .json(Rescanned(added: added, removed: known.count - (found.count - added)))
        }
    }

    private func thumbnail(_ id: String, size: Int) -> Response {
        guard let image = library.image(id, maxSide: size) else { return .error("502 Bad Gateway") }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { return .error("500 Internal Server Error") }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return .error("500 Internal Server Error") }
        return Response(type: "image/jpeg", body: data as Data, cache: "private, max-age=3600")
    }
}

/// Minimal HTTP/1.1 server bound to the loopback interface: one request per connection.
final class Server {
    private let listener: NWListener
    private let routes: Routes
    private let queue = DispatchQueue(label: "http", attributes: .concurrent)

    init(port: UInt16, routes: Routes) throws {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        listener = try NWListener(using: parameters)
        self.routes = routes
    }

    func start() {
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                print("Server failed: \(error)")
                exit(1)
            }
        }
        listener.newConnectionHandler = { [self] connection in
            connection.start(queue: queue)
            receive(connection, Data())
        }
        listener.start(queue: queue)
    }

    private func receive(_ connection: NWConnection, _ buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [self] chunk, _, complete, error in
            var request = buffered
            if let chunk { request.append(chunk) }
            if request.count > 1 << 20 {
                connection.cancel()
            } else if !answer(connection, request) {
                if complete || error != nil { connection.cancel() } else { receive(connection, request) }
            }
        }
    }

    /// Replies once the head and the whole body have arrived; false while more is needed.
    private func answer(_ connection: NWConnection, _ request: Data) -> Bool {
        guard let end = request.range(of: Data("\r\n\r\n".utf8)) else { return false }
        let lines = String(decoding: request[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = max(Int(headers["content-length"] ?? "") ?? 0, 0)
        let body = request[end.upperBound...]
        guard body.count >= length else { return false }

        let parts = lines[0].split(separator: " ")
        let response = parts.count == 3
            ? routes.respond(method: String(parts[0]), target: String(parts[1]), headers: headers, body: Data(body.prefix(length)))
            : .error("400 Bad Request")

        var message = Data("""
            HTTP/1.1 \(response.status)\r
            Content-Type: \(response.type)\r
            Content-Length: \(response.body.count)\r
            Cache-Control: \(response.cache)\r
            X-Content-Type-Options: nosniff\r
            Cross-Origin-Resource-Policy: same-origin\r
            X-Frame-Options: DENY\r
            Connection: close\r
            \r

            """.utf8)
        message.append(response.body)
        connection.send(content: message, completion: .contentProcessed { _ in connection.cancel() })
        return true
    }
}
