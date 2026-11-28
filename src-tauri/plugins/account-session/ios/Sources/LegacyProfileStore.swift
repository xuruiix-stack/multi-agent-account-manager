import Foundation
import UIKit
import WebKit

// MARK: - 统一资料存储抽象
//
// iOS 17+ 走原生多资料：WKWebsiteDataStore(forIdentifier:) / fetchAllDataStoreIdentifiers /
// remove(forIdentifier:)，与原实现保持一致。
// iOS 15/16 没有上述 API，走 LegacyProfileStore 回退实现（见下方说明）。
//
// 所有方法都必须在主线程调用，completion 也在主线程回调（WKHTTPCookieStore 只能在主线程使用）。
enum AccountProfileStore {
  /// 当前系统是否使用原生（iOS 17+）多资料隔离。
  static var usesNativeProfiles: Bool {
    if #available(iOS 17.0, *) {
      return true
    }
    return false
  }

  /// 同步取得某个资料对应的 data store。
  /// iOS 17+：原生持久化 store。
  /// iOS 15/16：进程内缓存的 nonPersistent store；注意此时**不保证**磁盘 Cookie 已恢复，
  /// 需要登录态的调用方请使用 `prepareDataStore(for:completion:)`。
  static func dataStore(for uuid: UUID) -> WKWebsiteDataStore {
    if #available(iOS 17.0, *) {
      return WKWebsiteDataStore(forIdentifier: uuid)
    }
    return LegacyProfileStore.shared.cachedStore(for: uuid)
  }

  /// 取得 data store，并确保（iOS 15/16 上）磁盘 Cookie 已全部 setCookie 完成后再回调。
  static func prepareDataStore(for uuid: UUID, completion: @escaping (WKWebsiteDataStore) -> Void) {
    if #available(iOS 17.0, *) {
      completion(WKWebsiteDataStore(forIdentifier: uuid))
      return
    }
    LegacyProfileStore.shared.prepareDataStore(for: uuid, completion: completion)
  }

  /// 列出已存在的资料 UUID。
  static func fetchProfileIds(_ completion: @escaping ([UUID]) -> Void) {
    if #available(iOS 17.0, *) {
      WKWebsiteDataStore.fetchAllDataStoreIdentifiers { uuids in
        completion(uuids)
      }
      return
    }
    completion(LegacyProfileStore.shared.fetchProfileIds())
  }

  static func profileExists(_ uuid: UUID, completion: @escaping (Bool) -> Void) {
    fetchProfileIds { uuids in
      completion(uuids.contains(uuid))
    }
  }

  /// 删除资料；资料不存在视为成功。
  static func removeProfile(_ uuid: UUID, completion: @escaping (Error?) -> Void) {
    if #available(iOS 17.0, *) {
      WKWebsiteDataStore.fetchAllDataStoreIdentifiers { uuids in
        guard uuids.contains(uuid) else {
          completion(nil)
          return
        }
        WKWebsiteDataStore.remove(forIdentifier: uuid) { err in
          completion(err)
        }
      }
      return
    }
    LegacyProfileStore.shared.removeProfile(uuid, completion: completion)
  }

  /// 把资料当前 Cookie 落盘。iOS 17+ 为空操作（原生 store 自动持久化）。
  static func persist(_ uuid: UUID, completion: (() -> Void)? = nil) {
    if #available(iOS 17.0, *) {
      completion?()
      return
    }
    LegacyProfileStore.shared.persist(uuid, completion: completion)
  }
}

// MARK: - iOS 15/16 回退实现
//
// 设计：
// - 每个账号 UUID 对应一个 `WKWebsiteDataStore.nonPersistent()`，进程内按 UUID 缓存同一个实例，
//   因此同一次 App 运行期内切走再切回来，Cookie / localStorage / IndexedDB / 内存缓存都还在。
// - Cookie 跨进程持久化：在以下时机把该 store 的全部 Cookie 序列化到
//   `Application Support/legacy-profiles/<uuid>.json`：
//     * Cookie 变化（WKHTTPCookieStoreObserver，1.5s 防抖）
//     * 会话关闭 / 切换账号（AccountWebViewController 调 persist）
//     * App 进入后台 / 即将终止（申请后台任务时间完成写盘）
//     * 导入 Cookie 之后
// - 打开会话前先把磁盘 Cookie 全部 setCookie 回 store，所有回调完成后才回调调用方去建 WebView、加载页面。
// - 资料"存在"的判定 = 磁盘上有 `<uuid>.json`（首次打开会话 / 导入 Cookie 时写入，可能为空列表），
//   用于 checkCapabilities 的 profileNames 以及冷启动 isColdStart 检查。
//
// 已知限制（可接受）：
// - **localStorage / sessionStorage / IndexedDB / Cache Storage / Service Worker 在 iOS 15/16 上不持久化**：
//   nonPersistent store 的这些数据只存在于内存，App 进程被杀后丢失。依赖 localStorage 保存 token 的
//   站点重启 App 后可能需要重新登录（依赖 Cookie 的站点不受影响）。
// - 会话 Cookie（无 expiresDate）也会被持久化，以便重启后保持登录；这比 Safari 的行为更"粘"。
final class LegacyProfileStore: NSObject {
  static let shared = LegacyProfileStore()

  private static let fileFormatVersion = 1
  private static let persistDebounce: TimeInterval = 1.5

  private var stores: [UUID: WKWebsiteDataStore] = [:]
  /// 已完成"磁盘 → store"恢复的资料。未恢复前禁止落盘，否则会用空 store 覆盖磁盘数据。
  private var restored: Set<UUID> = []
  private var pendingRestore: [UUID: [(WKWebsiteDataStore) -> Void]] = [:]
  private var observers: [UUID: CookieChangeObserver] = [:]
  private var debounceItems: [UUID: DispatchWorkItem] = [:]
  private let ioQueue = DispatchQueue(label: "account-session.legacy-profiles.io", qos: .utility)

  private override init() {
    super.init()
    let center = NotificationCenter.default
    center.addObserver(
      self,
      selector: #selector(handleAppWillResignOrBackground),
      name: UIApplication.didEnterBackgroundNotification,
      object: nil
    )
    center.addObserver(
      self,
      selector: #selector(handleAppWillResignOrBackground),
      name: UIApplication.willTerminateNotification,
      object: nil
    )
  }

  // MARK: 目录与文件

  private static var directoryURL: URL? {
    guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
      return nil
    }
    return base.appendingPathComponent("legacy-profiles", isDirectory: true)
  }

  private static func ensureDirectory() -> URL? {
    guard let dir = directoryURL else { return nil }
    if !FileManager.default.fileExists(atPath: dir.path) {
      do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      } catch {
        NSLog("[account-session] 创建 legacy-profiles 目录失败: %@", error.localizedDescription)
        return nil
      }
    }
    return dir
  }

  private static func fileURL(for uuid: UUID) -> URL? {
    return directoryURL?.appendingPathComponent("\(uuid.uuidString.lowercased()).json", isDirectory: false)
  }

  // MARK: 对外接口（主线程）

  func cachedStore(for uuid: UUID) -> WKWebsiteDataStore {
    if let existing = stores[uuid] {
      return existing
    }
    let store = WKWebsiteDataStore.nonPersistent()
    stores[uuid] = store
    return store
  }

  func prepareDataStore(for uuid: UUID, completion: @escaping (WKWebsiteDataStore) -> Void) {
    let store = cachedStore(for: uuid)
    if restored.contains(uuid) {
      completion(store)
      return
    }
    if pendingRestore[uuid] != nil {
      pendingRestore[uuid]?.append(completion)
      return
    }
    pendingRestore[uuid] = [completion]

    let cookies = Self.loadCookiesFromDisk(uuid)
    let group = DispatchGroup()
    for cookie in cookies {
      group.enter()
      store.httpCookieStore.setCookie(cookie) {
        group.leave()
      }
    }
    group.notify(queue: .main) { [weak self] in
      guard let self = self else { return }
      // 恢复期间资料被删除：丢弃本次恢复，但调用方仍需拿到一个 store 以免卡死。
      guard let current = self.stores[uuid], current === store else {
        let waiters = self.pendingRestore.removeValue(forKey: uuid) ?? []
        waiters.forEach { $0(store) }
        return
      }
      self.restored.insert(uuid)
      self.attachObserver(uuid: uuid, store: store)
      // 注意：这里不主动创建磁盘文件。只有真正打开会话（AccountWebViewController）或导入 Cookie 时
      // 才 persist 生成 <uuid>.json，避免 copy/export 一个不存在的资料时"凭空"创建资料。
      let waiters = self.pendingRestore.removeValue(forKey: uuid) ?? []
      waiters.forEach { $0(store) }
    }
  }

  func fetchProfileIds() -> [UUID] {
    var result = Set<UUID>()
    if let dir = Self.directoryURL,
       let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
      for name in names where name.hasSuffix(".json") {
        let stem = String(name.dropLast(".json".count))
        if let uuid = UUID(uuidString: stem) {
          result.insert(uuid)
        }
      }
    }
    return Array(result)
  }

  func removeProfile(_ uuid: UUID, completion: @escaping (Error?) -> Void) {
    debounceItems.removeValue(forKey: uuid)?.cancel()
    let store = stores.removeValue(forKey: uuid)
    restored.remove(uuid)
    if let observer = observers.removeValue(forKey: uuid) {
      store?.httpCookieStore.remove(observer)
    }

    let deleteFile: () -> Void = {
      self.ioQueue.async {
        var failure: Error?
        if let url = Self.fileURL(for: uuid), FileManager.default.fileExists(atPath: url.path) {
          do {
            try FileManager.default.removeItem(at: url)
          } catch {
            failure = error
          }
        }
        DispatchQueue.main.async {
          completion(failure)
        }
      }
    }

    if let store = store {
      store.removeData(
        ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(),
        modifiedSince: Date.distantPast
      ) {
        deleteFile()
      }
    } else {
      deleteFile()
    }
  }

  /// 把 store 的全部 Cookie 写入磁盘。资料未完成恢复时不写（避免空数据覆盖）。
  func persist(_ uuid: UUID, completion: (() -> Void)?) {
    debounceItems.removeValue(forKey: uuid)?.cancel()
    guard restored.contains(uuid), let store = stores[uuid] else {
      completion?()
      return
    }
    store.httpCookieStore.getAllCookies { [weak self] cookies in
      guard let self = self else {
        completion?()
        return
      }
      // 获取期间资料被删除：不要再把文件写回去。
      guard self.stores[uuid] === store else {
        completion?()
        return
      }
      let now = Date()
      let records = cookies
        .filter { cookie in
          if let exp = cookie.expiresDate, exp <= now { return false }
          return true
        }
        .map(StoredCookie.init(cookie:))
      let file = StoredCookieFile(version: Self.fileFormatVersion, savedAt: now.timeIntervalSince1970, cookies: records)
      self.ioQueue.async {
        Self.writeToDisk(file, uuid: uuid)
        if let completion = completion {
          DispatchQueue.main.async(execute: completion)
        }
      }
    }
  }

  // MARK: 生命周期 / Cookie 观察

  @objc private func handleAppWillResignOrBackground() {
    let ids = Array(restored)
    guard !ids.isEmpty else { return }
    var taskId: UIBackgroundTaskIdentifier = .invalid
    taskId = UIApplication.shared.beginBackgroundTask(withName: "legacy-profiles-persist") {
      if taskId != .invalid {
        UIApplication.shared.endBackgroundTask(taskId)
        taskId = .invalid
      }
    }
    let group = DispatchGroup()
    for uuid in ids {
      group.enter()
      persist(uuid) {
        group.leave()
      }
    }
    group.notify(queue: .main) {
      if taskId != .invalid {
        UIApplication.shared.endBackgroundTask(taskId)
        taskId = .invalid
      }
    }
  }

  private func attachObserver(uuid: UUID, store: WKWebsiteDataStore) {
    guard observers[uuid] == nil else { return }
    let observer = CookieChangeObserver { [weak self] in
      self?.schedulePersist(uuid)
    }
    observers[uuid] = observer
    store.httpCookieStore.add(observer)
  }

  private func schedulePersist(_ uuid: UUID) {
    debounceItems[uuid]?.cancel()
    let item = DispatchWorkItem { [weak self] in
      self?.persist(uuid, completion: nil)
    }
    debounceItems[uuid] = item
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.persistDebounce, execute: item)
  }

  // MARK: 磁盘读写

  private static func loadCookiesFromDisk(_ uuid: UUID) -> [HTTPCookie] {
    guard let url = fileURL(for: uuid),
          FileManager.default.fileExists(atPath: url.path) else {
      return []
    }
    do {
      let data = try Data(contentsOf: url)
      let file = try JSONDecoder().decode(StoredCookieFile.self, from: data)
      let now = Date()
      return file.cookies.compactMap { record -> HTTPCookie? in
        if let exp = record.expiresAt, Date(timeIntervalSince1970: exp) <= now {
          return nil
        }
        return record.makeCookie()
      }
    } catch {
      NSLog("[account-session] 读取 legacy profile Cookie 失败 (%@): %@", uuid.uuidString, error.localizedDescription)
      return []
    }
  }

  private static func writeToDisk(_ file: StoredCookieFile, uuid: UUID) {
    guard ensureDirectory() != nil, let url = fileURL(for: uuid) else { return }
    do {
      let data = try JSONEncoder().encode(file)
      // completeUntilFirstUserAuthentication：允许 App 在后台（锁屏后）写盘。
      try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    } catch {
      NSLog("[account-session] 写入 legacy profile Cookie 失败 (%@): %@", uuid.uuidString, error.localizedDescription)
    }
  }
}

// MARK: - Cookie 观察者

private final class CookieChangeObserver: NSObject, WKHTTPCookieStoreObserver {
  private let onChange: () -> Void

  init(onChange: @escaping () -> Void) {
    self.onChange = onChange
    super.init()
  }

  func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
    if Thread.isMainThread {
      onChange()
    } else {
      DispatchQueue.main.async(execute: onChange)
    }
  }
}

// MARK: - 序列化格式

private struct StoredCookieFile: Codable {
  let version: Int
  let savedAt: Double
  let cookies: [StoredCookie]
}

/// HTTPCookie.properties 的可 JSON 化表示（Date → 时间戳）。
private struct StoredCookie: Codable {
  let name: String
  let value: String
  let domain: String
  let path: String
  /// expiresDate 的 Unix 时间戳；nil 表示会话 Cookie。
  let expiresAt: Double?
  let secure: Bool
  let httpOnly: Bool
  /// HTTPCookieStringPolicy 原始值（"lax" / "strict"），nil 表示未设置。
  let sameSite: String?
  let version: Int
  let comment: String?
  let commentURL: String?
  let portList: [Int]?

  init(cookie: HTTPCookie) {
    name = cookie.name
    value = cookie.value
    domain = cookie.domain
    path = cookie.path
    expiresAt = cookie.expiresDate?.timeIntervalSince1970
    secure = cookie.isSecure
    httpOnly = cookie.isHTTPOnly
    sameSite = cookie.sameSitePolicy?.rawValue
    version = cookie.version
    comment = cookie.comment
    commentURL = cookie.commentURL?.absoluteString
    portList = cookie.portList?.map { $0.intValue }
  }

  func makeCookie() -> HTTPCookie? {
    var props: [HTTPCookiePropertyKey: Any] = [
      .name: name,
      .value: value,
      .domain: domain,
      .path: path.isEmpty ? "/" : path,
      .version: String(version),
    ]
    if let expiresAt = expiresAt {
      props[.expires] = Date(timeIntervalSince1970: expiresAt)
    }
    if secure {
      props[.secure] = "TRUE"
    }
    if httpOnly {
      // Foundation 没有公开 HttpOnly 常量，但 HTTPCookie(properties:) 识别该键。
      props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
    }
    if let sameSite = sameSite, !sameSite.isEmpty {
      props[.sameSitePolicy] = sameSite
    }
    if let comment = comment {
      props[.comment] = comment
    }
    if let commentURL = commentURL {
      props[.commentURL] = commentURL
    }
    if let portList = portList, !portList.isEmpty {
      props[.port] = portList.map(String.init).joined(separator: ",")
    }
    return HTTPCookie(properties: props)
  }
}
