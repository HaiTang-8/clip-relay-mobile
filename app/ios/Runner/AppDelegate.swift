import Flutter
import ImageIO
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    if let registrar = registrar(forPlugin: "ClipRelayPasteButton") {
      let channel = FlutterMethodChannel(name: "cliprelay/paste", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        if call.method == "isSupported" {
          if #available(iOS 16.0, *) { result(true) } else { result(false) }
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
      registrar.register(PasteButtonFactory(channel: channel), withId: "cliprelay/paste_button")
    }
    if let registrar = registrar(forPlugin: "ClipRelayPlatform") {
      let platformChannel = FlutterMethodChannel(name: "cliprelay/platform", binaryMessenger: registrar.messenger())
      platformChannel.setMethodCallHandler { [weak self] call, result in
        self?.handlePlatformCall(call, result: result)
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  private func handlePlatformCall(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "makeThumbnail":
      guard let args = call.arguments as? [String: Any],
            let path = args["path"] as? String,
            !path.isEmpty
      else {
        result(nil)
        return
      }
      let maxBytes = (args["maxBytes"] as? Int) ?? (32 * 1024)
      guard maxBytes > 0 else {
        result(nil)
        return
      }
      DispatchQueue.global(qos: .userInitiated).async {
        let data = Self.makeThumbnail(path: path, maxBytes: maxBytes)
        DispatchQueue.main.async {
          result(data.map { FlutterStandardTypedData(bytes: $0) })
        }
      }
    case "inspectEnvironment":
      DispatchQueue.global(qos: .utility).async {
        let info = Self.inspectEnvironment()
        DispatchQueue.main.async { result(info) }
      }
    case "cleanupSharedContainer":
      DispatchQueue.global(qos: .utility).async {
        let count = Self.cleanupSharedContainer()
        DispatchQueue.main.async { result(count) }
      }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func makeThumbnail(path: String, maxBytes: Int) -> Data? {
    let url = URL(fileURLWithPath: path)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let qualities: [CGFloat] = [0.7, 0.6, 0.5]
    for size in [240, 160, 96] {
      let encoded: Data? = autoreleasepool {
        let options: [CFString: Any] = [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceShouldCacheImmediately: true,
          kCGImageSourceThumbnailMaxPixelSize: size,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
          return nil
        }
        let image = UIImage(cgImage: cgImage)
        for quality in qualities {
          if let jpeg = image.jpegData(compressionQuality: quality), jpeg.count <= maxBytes {
            return jpeg
          }
        }
        return nil
      }
      if let data = encoded { return data }
    }
    return nil
  }

  private static func configuredAppGroup() -> String {
    (Bundle.main.object(forInfoDictionaryKey: "AppGroupId") as? String) ?? ""
  }

  private static func sharedContainerURL() -> URL? {
    let groupId = configuredAppGroup()
    guard !groupId.isEmpty else { return nil }
    return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupId)
  }

  private static func sharedContainerFiles(in containerUrl: URL) -> [URL] {
    let fm = FileManager.default
    let skipNames: Set<String> = ["Library", "SystemData", "Caches", "Preferences", "tmp"]
    var files: [URL] = []
    func collect(in dir: URL, allowSubdir: Bool) {
      guard let items = try? fm.contentsOfDirectory(
        at: dir,
        includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
        options: [.skipsHiddenFiles]
      ) else { return }
      for item in items {
        let name = item.lastPathComponent
        if name.hasPrefix(".") || skipNames.contains(name) {
          continue
        }
        let values = try? item.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
        if values?.isRegularFile == true {
          files.append(item)
        } else if allowSubdir, values?.isDirectory == true {
          let lower = name.lowercased()
          if lower == "shared" || lower.hasPrefix("shared-") {
            collect(in: item, allowSubdir: true)
          }
        }
      }
    }
    collect(in: containerUrl, allowSubdir: true)
    return files
  }

  private static func inspectEnvironment() -> [String: Any] {
    let bundleId = Bundle.main.bundleIdentifier ?? ""
    let groupId = configuredAppGroup()
    let containerUrl = sharedContainerURL()
    var writable = false
    var pendingCount = 0
    if let url = containerUrl {
      let fm = FileManager.default
      let probe = url.appendingPathComponent(".probe_\(UUID().uuidString)")
      if fm.createFile(atPath: probe.path, contents: Data(), attributes: nil) {
        defer { try? fm.removeItem(at: probe) }
        writable = true
      } else {
        writable = fm.isWritableFile(atPath: url.path)
      }
      pendingCount = sharedContainerFiles(in: url).count
    }
    return [
      "platform": "ios",
      "bundleId": bundleId,
      "configuredAppGroup": groupId,
      "appGroupContainerFound": containerUrl != nil,
      "appGroupWritable": writable,
      "pendingSharedFilesCount": pendingCount,
    ]
  }

  private static func cleanupSharedContainer() -> Int {
    let fm = FileManager.default
    var deleted = 0
    let groupId = configuredAppGroup()
    if !groupId.isEmpty, let defaults = UserDefaults(suiteName: groupId) {
      defaults.removeObject(forKey: "ShareKey")
      defaults.removeObject(forKey: "ShareMessageKey")
    }
    if let url = sharedContainerURL() {
      for file in sharedContainerFiles(in: url) {
        if (try? fm.removeItem(at: file)) != nil {
          deleted += 1
        }
      }
      if let entries = try? fm.contentsOfDirectory(
        at: url,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
      ) {
        for entry in entries {
          let lower = entry.lastPathComponent.lowercased()
          let isDir = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
          if isDir && (lower == "shared" || lower.hasPrefix("shared-")) {
            let children = (try? fm.contentsOfDirectory(atPath: entry.path)) ?? []
            if children.isEmpty {
              try? fm.removeItem(at: entry)
            }
          }
        }
      }
    }
    let cutoff = Date().addingTimeInterval(-3600)
    if let tempItems = try? fm.contentsOfDirectory(
      at: fm.temporaryDirectory,
      includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
      options: [.skipsHiddenFiles]
    ) {
      for item in tempItems where item.lastPathComponent.hasPrefix("paste-") {
        let values = try? item.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
        if values?.isRegularFile == true,
           let mtime = values?.contentModificationDate,
           mtime < cutoff,
           (try? fm.removeItem(at: item)) != nil {
          deleted += 1
        }
      }
    }
    return deleted
  }
}

final class PasteButtonFactory: NSObject, FlutterPlatformViewFactory {
  private let channel: FlutterMethodChannel

  init(channel: FlutterMethodChannel) {
    self.channel = channel
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    if #available(iOS 16.0, *) {
      let isDark = (args as? [String: Any])?["isDark"] as? Bool
      return PasteButtonView(frame: frame, viewId: viewId, isDark: isDark, channel: channel)
    }
    return EmptyPlatformView()
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

final class EmptyPlatformView: NSObject, FlutterPlatformView {
  func view() -> UIView { UIView() }
}

@available(iOS 16.0, *)
final class PasteTargetView: UIView {
  var onPaste: (([NSItemProvider]) -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [
      UTType.image.identifier, UTType.url.identifier, UTType.plainText.identifier, UTType.text.identifier,
    ])
  }

  required init?(coder: NSCoder) { nil }

  override func paste(itemProviders: [NSItemProvider]) {
    onPaste?(itemProviders)
  }
}

@available(iOS 16.0, *)
final class PasteButtonView: NSObject, FlutterPlatformView {
  private static let maxImageBytes = 100 * 1024 * 1024
  private static let imageRepresentations: [(uti: String, ext: String)] = [
    ("public.heic", "heic"),
    ("public.jpeg", "jpg"),
    ("public.png", "png"),
    ("com.compuserve.gif", "gif"),
    ("org.webmproject.webp", "webp"),
  ]

  private let container: PasteTargetView
  private let viewId: Int64
  private let channel: FlutterMethodChannel

  init(frame: CGRect, viewId: Int64, isDark: Bool?, channel: FlutterMethodChannel) {
    self.viewId = viewId
    self.channel = channel
    container = PasteTargetView(frame: frame)
    super.init()
    if let isDark = isDark {
      container.overrideUserInterfaceStyle = isDark ? .dark : .light
    }
    let configuration = UIPasteControl.Configuration()
    configuration.displayMode = .iconAndLabel
    configuration.cornerStyle = .capsule
    let control = UIPasteControl(configuration: configuration)
    if let isDark = isDark {
      control.overrideUserInterfaceStyle = isDark ? .dark : .light
    }
    control.target = container
    control.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(control)
    NSLayoutConstraint.activate([
      control.centerXAnchor.constraint(equalTo: container.centerXAnchor),
      control.centerYAnchor.constraint(equalTo: container.centerYAnchor),
      control.widthAnchor.constraint(lessThanOrEqualTo: container.widthAnchor),
      control.heightAnchor.constraint(lessThanOrEqualTo: container.heightAnchor),
    ])
    container.onPaste = { [weak self] providers in self?.handle(providers) }
  }

  func view() -> UIView { container }

  private func send(_ payload: [String: Any]) {
    var body = payload
    body["viewId"] = viewId
    DispatchQueue.main.async { [weak self] in
      self?.channel.invokeMethod("pasted", arguments: body)
    }
  }

  private func writePasteImage(_ data: Data, ext: String) {
    if data.count > Self.maxImageBytes {
      send(["error": "剪贴板图片超过 100 MB 上限"])
      return
    }
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("paste-\(UUID().uuidString).\(ext)")
    do {
      try data.write(to: url)
    } catch {
      try? FileManager.default.removeItem(at: url)
      send(["error": "写入临时图片失败：\(error.localizedDescription)"])
      return
    }
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        try? FileManager.default.removeItem(at: url)
        return
      }
      self.channel.invokeMethod("pasted", arguments: ["imagePath": url.path, "viewId": self.viewId])
    }
  }

  private func loadUIImageFallback(_ provider: NSItemProvider) {
    _ = provider.loadObject(ofClass: UIImage.self) { [weak self] object, error in
      guard let self = self else { return }
      if let error = error {
        self.send(["error": "读取剪贴板图片失败：\(error.localizedDescription)"])
        return
      }
      guard let image = object as? UIImage else {
        self.send(["error": "无法解析剪贴板图片"])
        return
      }
      guard let data = image.pngData() else {
        self.send(["error": "剪贴板图片编码失败"])
        return
      }
      self.writePasteImage(data, ext: "png")
    }
  }

  private func handle(_ providers: [NSItemProvider]) {
    guard let provider = providers.first else { return send([:]) }
    if let match = Self.imageRepresentations.first(where: { provider.hasItemConformingToTypeIdentifier($0.uti) }) {
      _ = provider.loadDataRepresentation(forTypeIdentifier: match.uti) { [weak self] data, error in
        guard let self = self else { return }
        if let data = data, error == nil, !data.isEmpty {
          self.writePasteImage(data, ext: match.ext)
          return
        }
        if provider.canLoadObject(ofClass: UIImage.self) {
          self.loadUIImageFallback(provider)
        } else if let error = error {
          self.send(["error": "读取剪贴板图片失败：\(error.localizedDescription)"])
        } else {
          self.send(["error": "无法解析剪贴板图片"])
        }
      }
    } else if provider.canLoadObject(ofClass: UIImage.self) {
      loadUIImageFallback(provider)
    } else if provider.canLoadObject(ofClass: URL.self) && !provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
      _ = provider.loadObject(ofClass: URL.self) { [weak self] url, error in
        guard let self = self else { return }
        if let error = error {
          self.send(["error": "读取剪贴板链接失败：\(error.localizedDescription)"])
          return
        }
        guard let url = url else {
          self.send(["error": "无法解析剪贴板链接"])
          return
        }
        if url.isFileURL {
          self.send(["error": "剪贴板中是本地文件，请使用「文件」按钮选择发送"])
          return
        }
        let text = url.absoluteString
        if text.isEmpty {
          self.send(["error": "无法解析剪贴板链接"])
        } else {
          self.send(["text": text])
        }
      }
    } else if provider.canLoadObject(ofClass: String.self) {
      _ = provider.loadObject(ofClass: String.self) { [weak self] text, error in
        guard let self = self else { return }
        if let error = error {
          self.send(["error": "读取剪贴板文本失败：\(error.localizedDescription)"])
          return
        }
        guard let text = text else {
          self.send(["error": "无法解析剪贴板文本"])
          return
        }
        self.send(["text": text])
      }
    } else {
      send(["error": "剪贴板内容暂不支持直接粘贴，请使用「文件」按钮选择发送"])
    }
  }
}
