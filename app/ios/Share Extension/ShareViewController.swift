import Foundation
import UIKit
import UniformTypeIdentifiers

class ShareViewController: UIViewController {
  private struct SharedItem: Encodable {
    let path: String
    let mimeType: String?
    let thumbnail: String?
    let duration: Double?
    let message: String?
    let type: String
  }

  private enum CopyOutcome {
    case copied(URL)
    case exceeded
    case failed
  }

  private final class ShareCollector {
    let groupURL: URL
    let queue = DispatchQueue(label: "cliprelay.share.queue")
    private var results: [Int: SharedItem] = [:]
    private var cumulativeBytes: Int64 = 0
    private var skippedOversize = false

    init(groupURL: URL) {
      self.groupURL = groupURL
    }

    func record(_ index: Int, _ item: SharedItem) {
      queue.sync {
        results[index] = item
      }
    }

    func copyFile(from srcURL: URL, preferredExt: String?, suggestedName: String?) -> CopyOutcome {
      queue.sync {
        let remaining = ShareViewController.maxTotalBytes - cumulativeBytes
        if remaining <= 0 {
          skippedOversize = true
          return .exceeded
        }
        let fileName = ShareViewController.sanitizedFileName(
          rawName: srcURL.lastPathComponent,
          suggestedName: suggestedName,
          preferredExt: preferredExt
        )
        let dir = groupURL.appendingPathComponent("shared-\(UUID().uuidString)", isDirectory: true)
        do {
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
          return .failed
        }
        let dstURL = dir.appendingPathComponent(fileName)
        guard let copyResult = ShareViewController.streamCopy(from: srcURL, to: dstURL, remainingBudget: remaining) else {
          try? FileManager.default.removeItem(at: dir)
          return .failed
        }
        if copyResult.exceeded {
          skippedOversize = true
          try? FileManager.default.removeItem(at: dir)
          return .exceeded
        }
        cumulativeBytes += copyResult.copied
        return .copied(dstURL)
      }
    }

    func writeData(_ data: Data, ext: String) -> CopyOutcome {
      queue.sync {
        let count = Int64(data.count)
        guard count > 0 else { return .failed }
        if cumulativeBytes + count > ShareViewController.maxTotalBytes {
          skippedOversize = true
          return .exceeded
        }
        let dir = groupURL.appendingPathComponent("shared-\(UUID().uuidString)", isDirectory: true)
        let dstURL = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
        do {
          try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
          try data.write(to: dstURL)
          cumulativeBytes += count
          return .copied(dstURL)
        } catch {
          try? FileManager.default.removeItem(at: dir)
          return .failed
        }
      }
    }

    func snapshot() -> (items: [SharedItem], oversize: Bool) {
      queue.sync {
        (results.keys.sorted().compactMap { results[$0] }, skippedOversize)
      }
    }
  }

  private static let maxTotalBytes: Int64 = 100 * 1024 * 1024
  private static let shareKey = "ShareKey"
  private static let shareMessageKey = "ShareMessageKey"
  private static let imageExtensionCandidates: [(uti: String, ext: String)] = [
    ("public.heic", "heic"),
    ("public.jpeg", "jpg"),
    ("public.png", "png"),
    ("com.compuserve.gif", "gif"),
    ("org.webmproject.webp", "webp"),
    ("public.heif", "heif"),
  ]

  private var handled = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !handled else { return }
    handled = true
    processShare()
  }

  private static func resolveHostAppBundleIdentifier() -> String? {
    guard let bundleId = Bundle.main.bundleIdentifier,
          let dotIndex = bundleId.lastIndex(of: "."),
          dotIndex > bundleId.startIndex
    else { return nil }
    return String(bundleId[..<dotIndex])
  }

  private static func resolveAppGroupId(hostBundleId: String) -> String {
    if let configured = Bundle.main.object(forInfoDictionaryKey: "AppGroupId") as? String,
       !configured.isEmpty,
       !configured.contains("$(") {
      return configured
    }
    return "group.\(hostBundleId)"
  }

  private func processShare() {
    guard let hostBundleId = Self.resolveHostAppBundleIdentifier() else {
      finishExtension()
      return
    }
    let appGroupId = Self.resolveAppGroupId(hostBundleId: hostBundleId)
    guard let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupId) else {
      presentAlert(
        title: "无法使用系统分享",
        message: "当前签名未启用 App Group 共享容器，请打开主应用通过相册或文件发送。"
      )
      return
    }

    let inputItems = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
    var providers: [NSItemProvider] = []
    var fallbackTexts: [String] = []
    for item in inputItems {
      if let attachments = item.attachments, !attachments.isEmpty {
        providers.append(contentsOf: attachments)
      } else if let text = item.attributedContentText?.string, !text.isEmpty {
        fallbackTexts.append(text)
      }
    }

    let group = DispatchGroup()
    let collector = ShareCollector(groupURL: groupURL)

    for (index, provider) in providers.enumerated() {
      if provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        || provider.hasItemConformingToTypeIdentifier(UTType.video.identifier) {
        let typeId = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
          ? UTType.movie.identifier
          : UTType.video.identifier
        let ext = Self.preferredExtension(for: provider, fallback: "mp4")
        let suggestedName = provider.suggestedName
        group.enter()
        provider.loadFileRepresentation(forTypeIdentifier: typeId) { url, _ in
          if let url = url {
            switch collector.copyFile(from: url, preferredExt: ext, suggestedName: suggestedName) {
            case .copied(let dstURL):
              collector.record(index, SharedItem(
                path: "file://" + dstURL.path,
                mimeType: Self.mimeType(for: dstURL, fallback: "video/mp4"),
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "video"
              ))
              group.leave()
              return
            case .exceeded:
              group.leave()
              return
            case .failed:
              break
            }
          }
          provider.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
            defer { group.leave() }
            guard let url = Self.extractFileURL(from: item) else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if case .copied(let dstURL) = collector.copyFile(from: url, preferredExt: ext, suggestedName: suggestedName) {
              collector.record(index, SharedItem(
                path: "file://" + dstURL.path,
                mimeType: Self.mimeType(for: dstURL, fallback: "video/mp4"),
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "video"
              ))
            }
          }
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
        let imageExt = Self.preferredImageExtension(for: provider)
        let suggestedName = provider.suggestedName
        group.enter()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
          if let url = url {
            switch collector.copyFile(from: url, preferredExt: imageExt, suggestedName: suggestedName) {
            case .copied(let dstURL):
              collector.record(index, SharedItem(
                path: "file://" + dstURL.path,
                mimeType: Self.mimeType(for: dstURL, fallback: "image/jpeg"),
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "image"
              ))
              group.leave()
              return
            case .exceeded:
              group.leave()
              return
            case .failed:
              break
            }
          }
          provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
            defer { group.leave() }
            if let url = Self.extractFileURL(from: item) {
              let accessed = url.startAccessingSecurityScopedResource()
              defer { if accessed { url.stopAccessingSecurityScopedResource() } }
              if case .copied(let dstURL) = collector.copyFile(from: url, preferredExt: imageExt, suggestedName: suggestedName) {
                collector.record(index, SharedItem(
                  path: "file://" + dstURL.path,
                  mimeType: Self.mimeType(for: dstURL, fallback: "image/jpeg"),
                  thumbnail: nil,
                  duration: nil,
                  message: nil,
                  type: "image"
                ))
              }
            } else if let image = item as? UIImage,
                      let png = image.pngData(),
                      case .copied(let dstURL) = collector.writeData(png, ext: "png") {
              collector.record(index, SharedItem(
                path: "file://" + dstURL.path,
                mimeType: "image/png",
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "image"
              ))
            } else if let data = item as? Data,
                      case .copied(let dstURL) = collector.writeData(data, ext: imageExt ?? "png") {
              collector.record(index, SharedItem(
                path: "file://" + dstURL.path,
                mimeType: Self.mimeType(for: dstURL, fallback: "image/png"),
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "image"
              ))
            }
          }
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
        let ext = Self.preferredExtension(for: provider, fallback: nil)
        let suggestedName = provider.suggestedName
        group.enter()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { url, _ in
          if let url = url {
            switch collector.copyFile(from: url, preferredExt: ext, suggestedName: suggestedName) {
            case .copied(let dstURL):
              collector.record(index, SharedItem(
                path: "file://" + dstURL.path,
                mimeType: Self.mimeType(for: dstURL, fallback: "application/octet-stream"),
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "file"
              ))
              group.leave()
              return
            case .exceeded:
              group.leave()
              return
            case .failed:
              break
            }
          }
          provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            defer { group.leave() }
            guard let url = Self.extractFileURL(from: item) else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if case .copied(let dstURL) = collector.copyFile(from: url, preferredExt: ext, suggestedName: suggestedName) {
              collector.record(index, SharedItem(
                path: "file://" + dstURL.path,
                mimeType: Self.mimeType(for: dstURL, fallback: "application/octet-stream"),
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "file"
              ))
            }
          }
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
        let ext = Self.preferredExtension(for: provider, fallback: nil)
        let suggestedName = provider.suggestedName
        group.enter()
        provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
          defer { group.leave() }
          guard let url = Self.extractURL(from: item) else { return }
          if url.isFileURL {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            if case .copied(let dstURL) = collector.copyFile(from: url, preferredExt: ext, suggestedName: suggestedName) {
              collector.record(index, SharedItem(
                path: "file://" + dstURL.path,
                mimeType: Self.mimeType(for: dstURL, fallback: "application/octet-stream"),
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "file"
              ))
            }
          } else {
            let value = url.absoluteString
            if !value.isEmpty {
              collector.record(index, SharedItem(
                path: value,
                mimeType: nil,
                thumbnail: nil,
                duration: nil,
                message: nil,
                type: "url"
              ))
            }
          }
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
        || provider.hasItemConformingToTypeIdentifier(UTType.text.identifier) {
        let typeId = provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier)
          ? UTType.plainText.identifier
          : UTType.text.identifier
        group.enter()
        provider.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
          defer { group.leave() }
          guard let text = Self.extractText(from: item), !text.isEmpty else { return }
          collector.record(index, SharedItem(
            path: text,
            mimeType: "text/plain",
            thumbnail: nil,
            duration: nil,
            message: nil,
            type: "text"
          ))
        }
      } else if provider.hasItemConformingToTypeIdentifier(UTType.data.identifier) {
        let ext = Self.preferredExtension(for: provider, fallback: nil)
        let suggestedName = provider.suggestedName
        group.enter()
        provider.loadFileRepresentation(forTypeIdentifier: UTType.data.identifier) { url, _ in
          defer { group.leave() }
          guard let url = url,
                case .copied(let dstURL) = collector.copyFile(from: url, preferredExt: ext, suggestedName: suggestedName)
          else { return }
          collector.record(index, SharedItem(
            path: "file://" + dstURL.path,
            mimeType: Self.mimeType(for: dstURL, fallback: "application/octet-stream"),
            thumbnail: nil,
            duration: nil,
            message: nil,
            type: "file"
          ))
        }
      }
    }

    if providers.isEmpty {
      for (offset, text) in fallbackTexts.enumerated() {
        collector.record(offset, SharedItem(
          path: text,
          mimeType: "text/plain",
          thumbnail: nil,
          duration: nil,
          message: nil,
          type: "text"
        ))
      }
    }

    group.notify(queue: .main) { [weak self] in
      guard let self = self else { return }
      let (ordered, oversize) = collector.snapshot()
      if ordered.isEmpty {
        if oversize {
          self.presentAlert(title: "无法分享", message: "分享文件超过 100 MB 上限。")
        } else {
          self.finishExtension()
        }
        return
      }
      if let encoded = try? JSONEncoder().encode(ordered),
         let defaults = UserDefaults(suiteName: appGroupId) {
        defaults.set(encoded, forKey: Self.shareKey)
        defaults.removeObject(forKey: Self.shareMessageKey)
        defaults.synchronize()
      }
      self.openHostAppAndComplete(hostBundleId: hostBundleId)
    }
  }

  private static func extractURL(from item: NSSecureCoding?) -> URL? {
    if let url = item as? URL { return url }
    if let data = item as? Data { return URL(dataRepresentation: data, relativeTo: nil) }
    if let str = item as? String { return URL(string: str) }
    return nil
  }

  private static func extractFileURL(from item: NSSecureCoding?) -> URL? {
    guard let url = extractURL(from: item), url.isFileURL else { return nil }
    return url
  }

  private static func extractText(from item: NSSecureCoding?) -> String? {
    if let text = item as? String { return text }
    if let attr = item as? NSAttributedString { return attr.string }
    if let data = item as? Data { return String(data: data, encoding: .utf8) }
    return nil
  }

  private static func preferredImageExtension(for provider: NSItemProvider) -> String? {
    for candidate in imageExtensionCandidates {
      if provider.hasItemConformingToTypeIdentifier(candidate.uti) {
        return candidate.ext
      }
    }
    return preferredExtension(for: provider, fallback: "jpg")
  }

  private static func preferredExtension(for provider: NSItemProvider, fallback: String?) -> String? {
    for id in provider.registeredTypeIdentifiers {
      if let ext = UTType(id)?.preferredFilenameExtension, !ext.isEmpty {
        return ext
      }
    }
    return fallback
  }

  private static func sanitizedFileName(rawName: String, suggestedName: String?, preferredExt: String?) -> String {
    let candidate = rawName.isEmpty ? (suggestedName ?? "") : rawName
    let stripped = candidate
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "\\", with: "_")
      .replacingOccurrences(of: ":", with: "_")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let cleaned = String(stripped.unicodeScalars.map { scalar -> Character in
      if scalar.value < 0x20 || scalar.value == 0x7F || "*?\"<>|".unicodeScalars.contains(scalar) {
        return "_"
      }
      return Character(scalar)
    }).prefix(120)
    var name = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
    if name.isEmpty || name.allSatisfy({ $0 == "." }) {
      name = UUID().uuidString
    }
    if !name.contains("."), let ext = preferredExt, !ext.isEmpty {
      name = "\(name).\(ext)"
    }
    return name
  }

  private static func mimeType(for url: URL, fallback: String) -> String {
    if !url.pathExtension.isEmpty,
       let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType {
      return mime
    }
    return fallback
  }

  private static func streamCopy(from srcURL: URL, to dstURL: URL, remainingBudget: Int64) -> (copied: Int64, exceeded: Bool)? {
    if let size = (try? srcURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init),
       size > remainingBudget {
      return (0, true)
    }
    guard let input = InputStream(url: srcURL),
          let output = OutputStream(url: dstURL, append: false)
    else { return nil }
    input.open()
    output.open()
    defer {
      input.close()
      output.close()
    }
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var total: Int64 = 0
    while true {
      let read = input.read(&buffer, maxLength: buffer.count)
      if read < 0 {
        try? FileManager.default.removeItem(at: dstURL)
        return nil
      }
      if read == 0 { break }
      total += Int64(read)
      if total > remainingBudget {
        try? FileManager.default.removeItem(at: dstURL)
        return (0, true)
      }
      var written = 0
      while written < read {
        let count = buffer.withUnsafeBufferPointer { ptr -> Int in
          guard let base = ptr.baseAddress else { return -1 }
          return output.write(base.advanced(by: written), maxLength: read - written)
        }
        if count <= 0 {
          try? FileManager.default.removeItem(at: dstURL)
          return nil
        }
        written += count
      }
    }
    return (total, false)
  }

  private func openHostAppAndComplete(hostBundleId: String) {
    guard let url = URL(string: "ShareMedia-\(hostBundleId):share") else {
      finishExtension()
      return
    }
    var responder: UIResponder? = self
    if #available(iOS 18.0, *) {
      while let current = responder {
        if let application = current as? UIApplication {
          application.open(url, options: [:]) { [weak self] _ in
            DispatchQueue.main.async { self?.finishExtension() }
          }
          return
        }
        responder = current.next
      }
      finishExtension()
    } else {
      let selector = sel_registerName("openURL:")
      while let current = responder {
        if current.responds(to: selector) {
          _ = current.perform(selector, with: url)
          break
        }
        responder = current.next
      }
      finishExtension()
    }
  }

  private func presentAlert(title: String, message: String) {
    let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: "好", style: .default) { [weak self] _ in
      self?.finishExtension()
    })
    present(alert, animated: true)
  }

  private func finishExtension() {
    extensionContext?.completeRequest(returningItems: [], completionHandler: nil)
  }
}
