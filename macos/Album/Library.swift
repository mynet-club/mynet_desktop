import AppKit
import CryptoKit
import SQLite3
import SwiftUI

private final class LocalOnly: NSObject, URLSessionTaskDelegate {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }
}
struct Account: Decodable {
  let logged_in: Bool
  private let user_id, tenant_id, node_id: String
  enum Keys: String, CodingKey { case logged_in, user_id, tenant_id, node_id }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: Keys.self)
    logged_in = try c.decode(Bool.self, forKey: .logged_in)
    func field(_ k: Keys) throws -> String {
      if let v = try? c.decode(String.self, forKey: k) { return v }
      return String(try c.decode(UInt64.self, forKey: k))
    }
    user_id = try field(.user_id)
    tenant_id = try field(.tenant_id)
    node_id = try field(.node_id)
  }
  var scope: String {
    let data = Data(
      "{\"User\":\"\(user_id)\",\"Tenant\":\"\(tenant_id)\",\"Profile\":\"\(tenant_id)\",\"Node\":\"\(node_id)\"}"
        .utf8)
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }
  static func current() async throws -> String {
    struct Envelope: Decodable { let data: Account }
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.timeoutIntervalForRequest = 5
    let session = URLSession(configuration: config, delegate: LocalOnly(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (data, response) = try await session.data(
      from: URL(string: "http://127.0.0.1:8096/api/v1/config/identity")!)
    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ArchiveError.unavailable }
    let account = try JSONDecoder().decode(Envelope.self, from: data).data
    guard account.logged_in else { throw ArchiveError.unavailable }
    return account.scope
  }
}
extension ArchiveConfig {
  static func senders(_ scope: String) throws -> [String] {
    let path = support.appendingPathComponent("var/xfer/" + scope + "/engine/xfer_state.sqlite3")
      .path
    var db: OpaquePointer?
    var stmt: OpaquePointer?
    defer {
      sqlite3_finalize(stmt)
      sqlite3_close(db)
    }
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
      sqlite3_prepare_v2(
        db,
        "SELECT sender_node_id FROM backup_trusted_senders WHERE enabled=1 ORDER BY sender_node_id",
        -1, &stmt, nil) == SQLITE_OK
    else { throw ArchiveError.database }
    var ids = [String]()
    while sqlite3_step(stmt) == SQLITE_ROW {
      if let raw = sqlite3_column_text(stmt, 0) {
        let id = String(cString: raw)
        if id.range(of: "^[0-9a-zA-Z_-]{1,80}$", options: .regularExpression) != nil {
          ids.append(id)
        }
      }
    }
    return ids
  }
}

@MainActor final class Library: ObservableObject {
  @Published var config: ArchiveConfig?
  @Published var report = AlbumReport()
  @Published var status = "正在连接本机 MyNet"
  @Published var working = false
  @Published var devices = [String]()
  @Published var scope = ""
  @Published var selected = ""
  @Published var name = "我的 iPhone"
  @Published var updated: Date?
  func refresh() {
    guard !working else { return }
    working = true
    Task {
      defer { working = false }
      do {
        let active = try await Account.current()
        let ids = try ArchiveConfig.senders(active)
        scope = active
        devices = ids
        guard let c = try? ArchiveConfig.read(), c.scope == active, ids.contains(c.device) else {
          config = nil
          report = AlbumReport()
          if !ids.contains(selected) { selected = ids.first ?? "" }
          status = ids.isEmpty ? "请在文件快传中授权手机" : "请选择要整理的手机"
          return
        }
        config = c
        let result = try await Task.detached(priority: .utility) { try AlbumArchive().sync(c) }
          .value
        report = result
        updated = Date()
        status =
          result.errors > 0
          ? "有 \(result.errors) 份资源未整理，请检查空间或权限"
          : "已整理 \(result.ready) 份资源 · " + albumSize(result.bytes)
      } catch ArchiveError.unavailable { status = "请确认已登录并接入目标磁盘" } catch {
        status = "等待本机接收服务或目录访问权限"
      }
    }
  }
  func choose() {
    guard var c = config, !working else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = "使用此位置"
    panel.message = "选择本地或外接磁盘上的私人目录。会在所选目录下建立设备文件夹，重新整理所有已接收资源。原位置内容保留。"
    guard panel.runModal() == .OK, let url = panel.url else { return }
    guard (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
      !url.path.hasPrefix(ArchiveConfig.support.path), !url.path.contains("/Mobile Documents/"),
      !url.path.contains("/CloudStorage/")
    else {
      status = "请选本机或外接磁盘的非云同步目录"
      return
    }
    c.destination = url
    save(c)
  }
  func save(_ c: ArchiveConfig) {
    do {
      guard c.scope == scope, devices.contains(c.device), ArchiveConfig.safe(c.name) else {
        throw ArchiveError.unsafe
      }
      try AlbumArchive().ensure(c.folder)
      try c.save()
      config = c
      report = AlbumReport()
      refresh()
    } catch { status = "保存失败，请检查目录和设备名称" }
  }
  func initial() {
    save(
      ArchiveConfig(
        scope: scope, device: selected, name: name,
        destination: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
          "Pictures/MyNet 相册备份")))
  }
  func open() {
    guard let c = config, FileManager.default.fileExists(atPath: c.folder.path) else {
      status = "请检查目标磁盘"
      return
    }
    NSWorkspace.shared.open(c.folder)
  }
}
func albumSize(_ bytes: Int64) -> String {
  ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

struct LibraryView: View {
  @ObservedObject var lib: Library
  var body: some View {
    VStack(alignment: .leading, spacing: 18) {
      Label("相册备份", systemImage: "photo.stack").font(.title.bold())
      if let c = lib.config {
        Label(c.name, systemImage: "iphone").font(.headline)
        Text(c.folder.path).textSelection(.enabled).foregroundStyle(.secondary)
        HStack {
          Button("打开备份目录") { lib.open() }.buttonStyle(.borderedProminent)
          Button("更改位置…") { lib.choose() }.disabled(lib.working)
        }
        Text("按拍摄年月整理。缺少拍摄日期的文件放在「日期未知」。更改位置不会删除旧文件。").font(.callout).foregroundStyle(.secondary)
      } else if !lib.devices.isEmpty {
        Picker("已授权手机", selection: $lib.selected) {
          ForEach(lib.devices, id: \.self) { id in Text("手机 · 尾号 " + String(id.suffix(4))).tag(id) }
        }
        TextField("设备文件夹名称", text: $lib.name)
        Button("开始整理") { lib.initial() }.disabled(lib.working)
      }
      Divider()
      HStack {
        Text(lib.status)
        Spacer()
        Button("刷新") { lib.refresh() }.disabled(lib.working)
      }
      if let d = lib.updated {
        Text("上次检查 " + d.formatted()).font(.caption).foregroundStyle(.secondary)
      }
    }.frame(width: 440, alignment: .leading).padding(26)
  }
}
@MainActor final class Delegate: NSObject, NSApplicationDelegate {
  let lib = Library()
  let icon = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
  var window: NSWindow?
  func applicationDidFinishLaunching(_ notification: Notification) {
    icon.button?.image = NSImage(
      systemSymbolName: "photo.stack", accessibilityDescription: "MyNet 相册备份")
    icon.button?.toolTip = "MyNet 相册备份"
    let menu = NSMenu()
    for (title, action) in [
      ("相册备份…", #selector(showWindow)), ("打开备份目录", #selector(openFolder)),
      ("退出相册整理", #selector(quit)),
    ] {
      let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
      item.target = self
    }
    icon.menu = menu
    lib.refresh()
    Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.lib.refresh() }
    }
    if !CommandLine.arguments.contains("--background") { showWindow() }
  }
  func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
  {
    showWindow()
    return true
  }
  @objc func quit() { NSApp.terminate(nil) }
  @objc func openFolder() { if lib.config != nil { lib.open() } else { showWindow() } }
  @objc func showWindow() {
    if window == nil {
      let view = NSHostingController(rootView: LibraryView(lib: lib))
      let w = NSWindow(contentViewController: view)
      w.title = "MyNet"
      w.styleMask = [.titled, .closable, .miniaturizable]
      w.isReleasedWhenClosed = false
      w.center()
      window = w
    }
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }
}
@main struct Main {
  @MainActor static func main() async {
    if CommandLine.arguments.contains("--version") {
      print("MyNet Album\nbuild: e2a99408")
      return
    }
    if CommandLine.arguments.contains("--check") {
      do {
        let config = try ArchiveConfig.read()
        guard try await Account.current() == config.scope,
          try ArchiveConfig.senders(config.scope).contains(config.device)
        else { throw ArchiveError.unsafe }
        let r = try AlbumArchive().sync(config)
        print("resources", r.total, "ready", r.ready, "bytes", r.bytes, "errors", r.errors)
        if r.errors != 0 { exit(1) }
      } catch {
        print("Archive unavailable", type(of: error))
        exit(1)
      }
      return
    }
    let app = NSApplication.shared
    let delegate = Delegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
  }
}
