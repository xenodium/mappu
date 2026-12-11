/*
 * This file is part of mappu.
 *
 * Copyright (C) 2026 Álvaro Ramírez https://xenodium.com
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 */

import AppKit
import CoreLocation
import CryptoKit
import Foundation
import LinkPresentation
import MapKit
import SwiftUI

@main
struct Mappu {
  static func main() {
    var arguments = Array(CommandLine.arguments.dropFirst())
    var near: String?
    var limit = 10
    var radiusKm: Double?
    var preview = false
    var map = false
    var cacheEnabled = true

    let validFlags = [
      "--near", "--limit", "--radius", "--preview", "--map", "--no-cache", "--help", "-h",
    ]

    if let index = arguments.firstIndex(of: "--help") ?? arguments.firstIndex(of: "-h") {
      arguments.remove(at: index)
      printUsage()
      exit(0)
    }

    if let index = arguments.firstIndex(of: "--preview") {
      preview = true
      arguments.remove(at: index)
    }

    if let index = arguments.firstIndex(of: "--map") {
      map = true
      arguments.remove(at: index)
    }

    if let index = arguments.firstIndex(of: "--no-cache") {
      cacheEnabled = false
      arguments.remove(at: index)
    }

    if let index = arguments.firstIndex(of: "--near") {
      arguments.remove(at: index)
      guard index < arguments.count else {
        Response.error(message: "--near requires a location argument").output()
        exit(1)
      }
      near = arguments[index]
      arguments.remove(at: index)
    }

    if let index = arguments.firstIndex(of: "--limit") {
      arguments.remove(at: index)
      guard index < arguments.count, let value = Int(arguments[index]), value > 0 else {
        Response.error(message: "--limit requires a positive integer argument").output()
        exit(1)
      }
      limit = value
      arguments.remove(at: index)
    }

    if let index = arguments.firstIndex(of: "--radius") {
      arguments.remove(at: index)
      guard index < arguments.count, let value = Double(arguments[index]), value > 0 else {
        Response.error(message: "--radius requires a positive number (kilometers)").output()
        exit(1)
      }
      radiusKm = value
      arguments.remove(at: index)
    }

    if let unknownFlag = arguments.first(where: { $0.hasPrefix("-") }) {
      Response.error(
        message:
          "Unknown flag '\(unknownFlag)'. Valid flags are: \(validFlags.joined(separator: ", "))"
      ).output()
      exit(1)
    }

    guard !arguments.isEmpty else {
      printUsage()
      exit(1)
    }

    let query = arguments.joined(separator: " ")

    Task { @MainActor in
      await runSearch(
        query: query, near: near, limit: limit, radiusKm: radiusKm, preview: preview,
        map: map, cacheEnabled: cacheEnabled)
    }

    RunLoop.current.run()
  }

  static func printUsage() {
    let programName = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent
    print(
      "Usage: \(programName) [--near \"location\"] [--limit N] [--radius KM] [--preview] [--map] [--no-cache] <query>"
    )
  }

  @MainActor
  static func runSearch(
    query: String, near: String?, limit: Int, radiusKm: Double?, preview: Bool,
    map: Bool, cacheEnabled: Bool
  ) async {
    do {
      let region = try await resolveRegion(near: near, radiusKm: radiusKm)
      var results = try await search(query: query, region: region, limit: limit)
      if preview {
        results = await attachPreviews(to: results, cacheEnabled: cacheEnabled)
      }
      var mapPath: String?
      if map {
        mapPath = try? await MapSnapshot.render(results: results, cacheEnabled: cacheEnabled)
      }
      Response.results(results, mapPath: mapPath).output()
      exit(0)
    } catch {
      Response.error(message: error.localizedDescription).output()
      exit(1)
    }
  }

  static func attachPreviews(to results: [SearchResult], cacheEnabled: Bool) async
    -> [SearchResult]
  {
    let placeholderPath = try? await Placeholder.path(cacheEnabled: cacheEnabled)

    return await withTaskGroup(of: (Int, String?).self) { group in
      for (index, result) in results.enumerated() {
        group.addTask {
          if let urlString = result.url, let url = URL(string: urlString),
            let path = try? await PreviewFetcher.imagePath(for: url, cacheEnabled: cacheEnabled)
          {
            return (index, path)
          }
          return (index, placeholderPath)
        }
      }

      var enriched = results
      for await (index, path) in group {
        if let path { enriched[index].image = path }
      }
      return enriched
    }
  }

  static func resolveRegion(near: String?, radiusKm: Double?) async throws -> MKCoordinateRegion {
    let derivedCity = cityFromTimeZone()
    let baseLocation = near ?? derivedCity ?? ""

    guard !baseLocation.isEmpty else {
      throw MappuError.locationUnavailable
    }

    let query: String
    if near == nil, let region = Locale.current.region?.identifier {
      query = "\(baseLocation), \(region)"
    } else {
      query = baseLocation
    }

    let placemarks: [CLPlacemark]
    do {
      placemarks = try await retryOnNetworkError {
        try await CLGeocoder().geocodeAddressString(query)
      }
    } catch let error as NSError
      where error.domain == kCLErrorDomain && error.code == CLError.geocodeFoundNoResult.rawValue
    {
      throw MappuError.locationNotFound(query, derivedFromTimeZone: near == nil)
    }

    guard let placemark = placemarks.first, let coordinate = placemark.location?.coordinate else {
      throw MappuError.locationNotFound(query, derivedFromTimeZone: near == nil)
    }

    let resolvedSpan =
      radiusKm.map { span(radiusKm: $0, latitude: coordinate.latitude) }
      ?? span(for: placemark)
    return MKCoordinateRegion(center: coordinate, span: resolvedSpan)
  }

  static func span(radiusKm: Double, latitude: Double) -> MKCoordinateSpan {
    let metersPerDegreeLat = 111_320.0
    let latDelta = (radiusKm * 1000 * 2) / metersPerDegreeLat
    let lonDelta = latDelta / max(cos(latitude * .pi / 180), 0.01)
    return MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta)
  }

  static func span(for placemark: CLPlacemark) -> MKCoordinateSpan {
    let defaultSpan = MKCoordinateSpan(latitudeDelta: 0.5, longitudeDelta: 0.5)
    guard let region = placemark.region as? CLCircularRegion,
      let latitude = placemark.location?.coordinate.latitude
    else {
      return defaultSpan
    }

    let metersPerDegreeLat = 111_320.0
    let latDelta = (region.radius * 2) / metersPerDegreeLat
    let lonDelta = latDelta / max(cos(latitude * .pi / 180), 0.01)
    return MKCoordinateSpan(
      latitudeDelta: max(0.05, min(latDelta, 5.0)),
      longitudeDelta: max(0.05, min(lonDelta, 5.0))
    )
  }

  static func retryOnNetworkError<T>(
    attempts: Int = 3,
    initialDelay: TimeInterval = 0.4,
    _ operation: () async throws -> T
  ) async throws -> T {
    var delay = initialDelay
    for attempt in 1...attempts {
      do {
        return try await operation()
      } catch let error as NSError
        where error.domain == kCLErrorDomain && error.code == CLError.network.rawValue
          && attempt < attempts
      {
        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        delay *= 2
      }
    }
    return try await operation()
  }

  static func cityFromTimeZone() -> String? {
    let identifier = TimeZone.current.identifier
    guard let last = identifier.split(separator: "/").last else { return nil }
    let city = last.replacingOccurrences(of: "_", with: " ")
    let skip: Set<String> = ["UTC", "GMT", "UCT", "Universal", "Zulu"]
    return skip.contains(city) ? nil : city
  }

  static func search(query: String, region: MKCoordinateRegion, limit: Int) async throws
    -> [SearchResult]
  {
    let request = MKLocalSearch.Request()
    request.naturalLanguageQuery = query
    request.region = region
    request.resultTypes = [.pointOfInterest, .address]

    let search = MKLocalSearch(request: request)
    let response = try await search.start()

    return response.mapItems.prefix(limit).map(SearchResult.init(mapItem:))
  }
}

struct SearchResult {
  let name: String?
  let address: String?
  let neighborhood: String?
  let areasOfInterest: [String]
  let countryCode: String?
  let timeZone: String?
  let phone: String?
  let url: String?
  let mapsUrl: String?
  let mapItemIdentifier: String?
  let category: String?
  let latitude: Double
  let longitude: Double
  var image: String?

  init(mapItem: MKMapItem) {
    self.name = mapItem.name
    self.address = SearchResult.formatAddress(mapItem.placemark)
    self.neighborhood = mapItem.placemark.subLocality
    self.areasOfInterest = mapItem.placemark.areasOfInterest ?? []
    self.countryCode = mapItem.placemark.isoCountryCode
    self.timeZone = mapItem.timeZone?.identifier
    self.phone = mapItem.phoneNumber
    self.url = mapItem.url?.absoluteString.trimmingTrailingSlashes()
    self.category = mapItem.pointOfInterestCategory?.rawValue
      .replacingOccurrences(of: "MKPOICategory", with: "")
    self.latitude = mapItem.placemark.coordinate.latitude
    self.longitude = mapItem.placemark.coordinate.longitude
    self.mapsUrl = SearchResult.appleMapsURL(
      name: mapItem.name, latitude: latitude, longitude: longitude)
    self.mapItemIdentifier = mapItem.identifier?.rawValue
    self.image = nil
  }

  static func appleMapsURL(name: String?, latitude: Double, longitude: Double) -> String? {
    var components = URLComponents(string: "https://maps.apple.com/")
    var items: [URLQueryItem] = [
      URLQueryItem(name: "ll", value: "\(latitude),\(longitude)")
    ]
    if let name { items.append(URLQueryItem(name: "q", value: name)) }
    components?.queryItems = items
    return components?.url?.absoluteString
  }

  static func formatAddress(_ placemark: MKPlacemark) -> String? {
    let parts = [
      [placemark.subThoroughfare, placemark.thoroughfare]
        .compactMap { $0 }
        .joined(separator: " "),
      placemark.locality,
      placemark.administrativeArea,
      placemark.postalCode,
      placemark.country,
    ].compactMap { $0?.isEmpty == false ? $0 : nil }

    return parts.isEmpty ? nil : parts.joined(separator: ", ")
  }

  var dictionary: [String: Any] {
    var dict: [String: Any] = [
      "coordinate": ["lat": latitude, "lng": longitude]
    ]
    if let name { dict["name"] = name }
    if let address { dict["address"] = address }
    if let neighborhood { dict["neighborhood"] = neighborhood }
    if !areasOfInterest.isEmpty { dict["areasOfInterest"] = areasOfInterest }
    if let countryCode { dict["countryCode"] = countryCode }
    if let timeZone { dict["timeZone"] = timeZone }
    if let phone { dict["phone"] = phone }
    if let url { dict["url"] = url }
    if let mapsUrl { dict["mapsUrl"] = mapsUrl }
    if let mapItemIdentifier { dict["mapItemId"] = mapItemIdentifier }
    if let category { dict["category"] = category }
    if let image { dict["image"] = image }
    return dict
  }
}

extension String {
  func trimmingTrailingSlashes() -> String {
    var result = self
    while result.hasSuffix("/") && !result.hasSuffix("://") {
      result.removeLast()
    }
    return result
  }
}

struct StderrSilencer {
  private let savedStderr: Int32
  private let savedStdout: Int32

  init() {
    savedStderr = dup(STDERR_FILENO)
    savedStdout = dup(STDOUT_FILENO)
    let devNull = open("/dev/null", O_WRONLY)
    if devNull != -1 {
      if savedStderr != -1 { dup2(devNull, STDERR_FILENO) }
      if savedStdout != -1 { dup2(devNull, STDOUT_FILENO) }
      close(devNull)
    }
  }

  func restore() {
    if savedStderr != -1 {
      dup2(savedStderr, STDERR_FILENO)
      close(savedStderr)
    }
    if savedStdout != -1 {
      dup2(savedStdout, STDOUT_FILENO)
      close(savedStdout)
    }
  }
}

enum PreviewFetcher {
  static func imagePath(for url: URL, cacheEnabled: Bool) async throws -> String? {
    let cacheURL = try cacheURL(for: url)

    if cacheEnabled && FileManager.default.fileExists(atPath: cacheURL.path) {
      return cacheURL.path
    }

    let metadata = try await fetchMetadata(for: url)
    guard let imageProvider = metadata.imageProvider else { return nil }

    let image: NSImage? = try await withCheckedThrowingContinuation { continuation in
      imageProvider.loadObject(ofClass: NSImage.self) { object, error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume(returning: object as? NSImage)
        }
      }
    }

    guard let image,
      let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let pngData = bitmap.representation(using: .png, properties: [:])
    else {
      return nil
    }

    try pngData.write(to: cacheURL)
    return cacheURL.path
  }

  private static func fetchMetadata(for url: URL) async throws -> LPLinkMetadata {
    let silencer = StderrSilencer()
    let provider = LPMetadataProvider()
    provider.timeout = 8
    do {
      let metadata = try await provider.startFetchingMetadata(for: url)
      silencer.restore()
      return metadata
    } catch {
      silencer.restore()
      throw error
    }
  }

  private static func cacheURL(for url: URL) throws -> URL {
    let key = "image-" + url.absoluteString
    guard let data = key.data(using: .utf8) else {
      throw MappuError.cacheKeyEncodingFailed
    }
    let hash = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()

    let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("mappu")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    return dir.appendingPathComponent("\(hash).png")
  }
}

enum Placeholder {
  static func path(cacheEnabled: Bool) async throws -> String {
    let url = try cacheURL()
    if cacheEnabled && FileManager.default.fileExists(atPath: url.path) {
      return url.path
    }
    try await render(to: url)
    return url.path
  }

  private static func cacheURL() throws -> URL {
    let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("mappu")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("placeholder.png")
  }

  @MainActor
  private static func render(to url: URL) async throws {
    let view = ZStack {
      Color(white: 0.92)
      Image(systemName: "photo.badge.exclamationmark")
        .font(.system(size: 40, weight: .regular))
        .foregroundStyle(Color(white: 0.5))
    }
    .frame(width: 300, height: 200)

    let renderer = ImageRenderer(content: view)
    renderer.scale = 2

    guard let nsImage = renderer.nsImage,
      let tiff = nsImage.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:])
    else {
      throw MappuError.placeholderRenderFailed
    }

    try png.write(to: url)
  }
}

enum MapSnapshot {
  @MainActor
  static func render(results: [SearchResult], cacheEnabled: Bool) async throws -> String? {
    guard !results.isEmpty else { return nil }

    let coordinates = results.map {
      CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude)
    }
    let labels = results.map { $0.name ?? "?" }
    let size = CGSize(width: 800, height: 600)
    let cacheFile = try cacheURL(coordinates: coordinates, labels: labels, size: size)

    if cacheEnabled && FileManager.default.fileExists(atPath: cacheFile.path) {
      return cacheFile.path
    }

    let options = MKMapSnapshotter.Options()
    options.region = boundingRegion(for: coordinates)
    options.size = size
    options.mapType = .standard

    let silencer = StderrSilencer()
    let snapshot: MKMapSnapshotter.Snapshot
    do {
      snapshot = try await MKMapSnapshotter(options: options).start()
      silencer.restore()
    } catch {
      silencer.restore()
      throw error
    }
    let annotated = drawAnnotations(on: snapshot, coordinates: coordinates, labels: labels)

    guard let tiff = annotated.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:])
    else {
      throw MappuError.mapRenderFailed
    }

    try png.write(to: cacheFile)
    return cacheFile.path
  }

  static func boundingRegion(for coordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion {
    let lats = coordinates.map(\.latitude)
    let lngs = coordinates.map(\.longitude)
    let minLat = lats.min() ?? 0
    let maxLat = lats.max() ?? 0
    let minLng = lngs.min() ?? 0
    let maxLng = lngs.max() ?? 0

    let center = CLLocationCoordinate2D(
      latitude: (minLat + maxLat) / 2,
      longitude: (minLng + maxLng) / 2
    )

    let latSpan = max((maxLat - minLat) * 1.4, 0.01)
    let lngSpan = max((maxLng - minLng) * 1.4, 0.01)

    return MKCoordinateRegion(
      center: center,
      span: MKCoordinateSpan(latitudeDelta: latSpan, longitudeDelta: lngSpan)
    )
  }

  struct PinPlacement {
    let label: String
    let size: CGSize
    let anchor: CGPoint
    var rendered: CGPoint

    var radius: CGFloat { max(size.width, size.height) / 2 }
  }

  @MainActor static let pillFont = NSFont.boldSystemFont(ofSize: 12)
  static let pillHPad: CGFloat = 10
  static let pillVPad: CGFloat = 5

  @MainActor
  static func pillSize(for label: String) -> CGSize {
    let textSize = (label as NSString).size(withAttributes: [.font: pillFont])
    return CGSize(
      width: ceil(textSize.width) + pillHPad * 2,
      height: ceil(textSize.height) + pillVPad * 2
    )
  }

  @MainActor
  static func drawAnnotations(
    on snapshot: MKMapSnapshotter.Snapshot, coordinates: [CLLocationCoordinate2D],
    labels: [String]
  ) -> NSImage {
    let image = NSImage(size: snapshot.image.size)
    image.lockFocus()
    defer { image.unlockFocus() }

    snapshot.image.draw(in: NSRect(origin: .zero, size: snapshot.image.size))

    var placements: [PinPlacement] = zip(coordinates, labels).map { coord, label in
      let p = snapshot.point(for: coord)
      return PinPlacement(label: label, size: pillSize(for: label), anchor: p, rendered: p)
    }

    spreadOverlaps(&placements)

    for p in placements where p.anchor != p.rendered {
      drawLeader(from: p.rendered, to: p.anchor)
    }
    for p in placements {
      drawPill(at: p.rendered, label: p.label, size: p.size)
    }

    return image
  }

  static func spreadOverlaps(_ placements: inout [PinPlacement]) {
    let maxRadius = placements.map(\.radius).max() ?? 16
    let minSeparation = maxRadius * 2 + 8
    var visited = Array(repeating: false, count: placements.count)

    for seed in placements.indices {
      if visited[seed] { continue }
      var cluster = [seed]
      visited[seed] = true
      var head = 0
      while head < cluster.count {
        let a = placements[cluster[head]].anchor
        for candidate in placements.indices where !visited[candidate] {
          let b = placements[candidate].anchor
          if hypot(a.x - b.x, a.y - b.y) < minSeparation {
            visited[candidate] = true
            cluster.append(candidate)
          }
        }
        head += 1
      }

      guard cluster.count > 1 else { continue }

      let cx = cluster.map { placements[$0].anchor.x }.reduce(0, +) / CGFloat(cluster.count)
      let cy = cluster.map { placements[$0].anchor.y }.reduce(0, +) / CGFloat(cluster.count)

      let circumferenceRadius = minSeparation * CGFloat(cluster.count) / (2 * .pi)
      let spreadRadius = max(minSeparation * 0.9, circumferenceRadius)

      let sorted = cluster.sorted { a, b in
        atan2(placements[a].anchor.y - cy, placements[a].anchor.x - cx)
          < atan2(placements[b].anchor.y - cy, placements[b].anchor.x - cx)
      }
      let startAngle = atan2(
        placements[sorted[0]].anchor.y - cy,
        placements[sorted[0]].anchor.x - cx
      )
      let step = 2 * .pi / Double(cluster.count)

      for (offset, idx) in sorted.enumerated() {
        let angle = startAngle + step * Double(offset)
        var rendered = CGPoint(
          x: cx + spreadRadius * cos(angle),
          y: cy + spreadRadius * sin(angle)
        )

        let anchor = placements[idx].anchor
        let minLineLength = placements[idx].radius + 12
        let dx = rendered.x - anchor.x
        let dy = rendered.y - anchor.y
        let dist = hypot(dx, dy)
        if dist < minLineLength {
          if dist < 0.001 {
            rendered.x = anchor.x + minLineLength * cos(angle)
            rendered.y = anchor.y + minLineLength * sin(angle)
          } else {
            let scale = minLineLength / dist
            rendered.x = anchor.x + dx * scale
            rendered.y = anchor.y + dy * scale
          }
        }
        placements[idx].rendered = rendered
      }
    }

    repelOverlaps(&placements)
  }

  static func repelOverlaps(_ placements: inout [PinPlacement]) {
    let margin: CGFloat = 4
    for _ in 0..<25 {
      var moved = false
      for i in 0..<placements.count {
        for j in (i + 1)..<placements.count {
          let minDist = placements[i].radius + placements[j].radius + margin
          let dx = placements[j].rendered.x - placements[i].rendered.x
          let dy = placements[j].rendered.y - placements[i].rendered.y
          let dist = hypot(dx, dy)
          if dist < 0.001 {
            placements[i].rendered.x -= minDist / 2
            placements[j].rendered.x += minDist / 2
            moved = true
          } else if dist < minDist {
            let half = (minDist - dist) / 2
            let nx = dx / dist
            let ny = dy / dist
            placements[i].rendered.x -= nx * half
            placements[i].rendered.y -= ny * half
            placements[j].rendered.x += nx * half
            placements[j].rendered.y += ny * half
            moved = true
          }
        }
      }
      if !moved { break }
    }
  }

  @MainActor
  static func drawLeader(from start: CGPoint, to end: CGPoint) {
    let dx = end.x - start.x
    let dy = end.y - start.y
    let length = hypot(dx, dy)
    guard length > 0.001 else { return }

    let ux = dx / length
    let uy = dy / length

    let arrowLength: CGFloat = 4
    let arrowWidth: CGFloat = 3
    let shaftEnd = CGPoint(x: end.x - ux * arrowLength, y: end.y - uy * arrowLength)

    let shaft = NSBezierPath()
    shaft.move(to: start)
    shaft.line(to: shaftEnd)
    shaft.lineWidth = 2
    NSColor.white.setStroke()
    shaft.stroke()

    let perpX = -uy
    let perpY = ux
    let left = CGPoint(
      x: shaftEnd.x + perpX * arrowWidth, y: shaftEnd.y + perpY * arrowWidth)
    let right = CGPoint(
      x: shaftEnd.x - perpX * arrowWidth, y: shaftEnd.y - perpY * arrowWidth)

    let head = NSBezierPath()
    head.move(to: end)
    head.line(to: left)
    head.line(to: right)
    head.close()
    NSColor.white.setFill()
    head.fill()
  }

  @MainActor
  static func drawPill(at center: CGPoint, label: String, size: CGSize) {
    let rect = NSRect(
      x: center.x - size.width / 2,
      y: center.y - size.height / 2,
      width: size.width,
      height: size.height
    )
    let pill = NSBezierPath(
      roundedRect: rect, xRadius: size.height / 2, yRadius: size.height / 2)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -2)
    shadow.shadowBlurRadius = 3
    shadow.shadowColor = NSColor(white: 0, alpha: 0.35)
    shadow.set()
    NSColor.systemRed.setFill()
    pill.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSColor.white.setStroke()
    pill.lineWidth = 2
    pill.stroke()

    let text = label as NSString
    let attrs: [NSAttributedString.Key: Any] = [
      .font: pillFont,
      .foregroundColor: NSColor.white,
    ]
    let textSize = text.size(withAttributes: attrs)
    text.draw(
      at: NSPoint(x: center.x - textSize.width / 2, y: center.y - textSize.height / 2),
      withAttributes: attrs)
  }

  private static func cacheURL(
    coordinates: [CLLocationCoordinate2D], labels: [String], size: CGSize
  ) throws -> URL {
    let key = "map-"
      + zip(coordinates, labels).map { coord, label in
        "\(coord.latitude),\(coord.longitude):\(label)"
      }.joined(separator: "|")
      + "-\(Int(size.width))x\(Int(size.height))"
    guard let data = key.data(using: .utf8) else {
      throw MappuError.cacheKeyEncodingFailed
    }
    let hash = SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()

    let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("mappu")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("map-\(hash).png")
  }
}

enum MappuError: Error, LocalizedError {
  case locationNotFound(String, derivedFromTimeZone: Bool)
  case locationUnavailable
  case cacheKeyEncodingFailed
  case placeholderRenderFailed
  case mapRenderFailed

  var errorDescription: String? {
    switch self {
    case .locationNotFound(let query, let derived):
      let suffix = derived ? " (derived from TimeZone \(TimeZone.current.identifier))" : ""
      return "Could not geocode location: '\(query)'\(suffix). Try --near \"<location>\"."
    case .locationUnavailable:
      return "Could not determine a default location from the system timezone. Pass --near \"<location>\"."
    case .cacheKeyEncodingFailed:
      return "Failed to encode cache key as UTF-8"
    case .placeholderRenderFailed:
      return "Failed to render placeholder image"
    case .mapRenderFailed:
      return "Failed to render map snapshot"
    }
  }
}

enum Response {
  case results([SearchResult], mapPath: String?)
  case error(message: String)

  func output() {
    let object: Any

    switch self {
    case .results(let results, let mapPath):
      var dict: [String: Any] = ["results": results.map { $0.dictionary }]
      if let mapPath { dict["map"] = mapPath }
      object = dict
    case .error(let message):
      object = ["error": message]
    }

    do {
      let data = try JSONSerialization.data(
        withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
      if let string = String(data: data, encoding: .utf8) {
        print(string)
      } else {
        fputs("Error: Failed to convert JSON data to string\n", stderr)
        exit(1)
      }
    } catch {
      fputs("Error: Failed to encode response as JSON: \(error.localizedDescription)\n", stderr)
      exit(1)
    }
  }
}

