import Foundation
import UIKit
import WebKit

/// 账号资料存储抽象层。
/// - iOS 17+：沿用系统 `WKWebsiteDataStore(forIdentifier:)`，完整持久化隔离（Cookie / localStorage / IndexedDB / 缓存）。
/// - iOS 16：每个账号一个独立的 `WKWebsiteDataStore.nonPersistent()`（进程内互相隔离），
///   Cookie 与 localStorage 以快照形式按账号 UUID 落盘到 Application Support（系统文件加密、排除 iCloud 备份），
///   打开账号前先恢复快照。IndexedDB / Cache / Service Worker 不跨进程保留。
enum ProfileStore {
  static var usesLegacyJar: Bool {
    if #available(iOS 17.0, *) {
      return false
    }
    return true
  }

  static func dataStore(for uuid: UUID) -> WKWebsiteDataStore {
    if #available(iOS 17.0, *) {
      return WKWebsiteDataStore(forIdentifier: uuid)
    }
    return LegacyProfileJar.shared.store(for: uuid)
  }

  /// 返回已恢复快照的 DataStore；iOS 17+ 同步回调。
  static func prepare(_ uuid: UUID, completion: @escaping (WKWebsiteDataStore) -> Void) {
    if #available(iOS 17.0, *) {
      completion(WKWebsiteDataStore(forIdentifier: uuid))
      return
    }
    LegacyProfileJar.shared.prepare(uuid, completion: completion)
  }

  static func listProfiles(_ completion: @escaping ([UUID]) -> Void) {
    if #available(iOS 17.0, *) {
      WKWebsiteDataStore.fetchAllDataStoreIdentifiers { uuids in
        completion(uuids)
      }
      return
    }
    completion(LegacyProfileJar.shared.allProfiles())
  }

  static func remove(_ uuid: UUID, completion: @escaping (Error?) -> Void) {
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
    LegacyProfileJar.shared.remove(uuid, completion: completion)
  }

  static func persist(_ uuid: UUID, completion: (() -> Void)? = nil) {
    if #available(iOS 17.0, *) {
      completion?()
      return
    }
    LegacyProfileJar.shared.persistCookies(uuid, completion: completion)
  }

  static func saveLocalStorage(_ uuid: UUID, snapshotJson: String) {
    guard usesLegacyJar else { return }
    LegacyProfileJar.shared.saveLocalStorage(uuid, snapshotJson: snapshotJson)
  }

  static func localStorageRestoreScript(_ uuid: UUID) -> String? {
    guard usesLegacyJar else { return nil }
    return LegacyProfileJar.shared.localStorageRestoreScript(uuid)
  }

  static let localStorageDumpJs = #"""
  (function () {
    try {
      if (!window.localStorage || !location.origin || location.origin === "null") { return null; }
      var items = {};
      for (var i = 0; i < localStorage.length; i++) {
        var k = localStorage.key(i);
        items[k] = localStorage.getItem(k);
      }
      return JSON.stringify({ origin: location.origin, items: items });
    } catch (e) {
      return null;
    }
  })();
  """#
}

final class LegacyProfileJar {
  static let shared = LegacyProfileJar()

  private static let maxLocalStorageBytes = 2 * 1024 * 1024

  private var stores: [UUID: WKWebsiteDataStore] = [:]
  private var restored: Set<UUID> = []
  private var pending: [UUID: [(WKWebsiteDataStore) -> Void]] = [:]
  private let rootDir: URL

  private init() {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? URL(fileURLWithPath: NSTemporaryDirectory())
    rootDir = base.appendingPathComponent("legacy-profiles", isDirectory: true)
    Self.ensureDirectory(rootDir)

    let center = NotificationCenter.default
    center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
      self?.persistAll()
    }
    center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
      self?.persistAll()
    }
  }

  private static func ensureDirectory(_ url: URL) {
    let fm = FileManager.default
    if !fm.fileExists(atPath: url.path) {
      try? fm.createDirectory(
        at: url,
        withIntermediateDirectories: true,
        attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
      )
    }
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var mutableUrl = url
    try? mutableUrl.setResourceValues(values)
  }

  private func profileDir(_ uuid: UUID) -> URL {
    rootDir.appendingPathComponent(uuid.uuidString.lowercased(), isDirectory: true)
  }

  private func cookieFile(_ uuid: UUID) -> URL {
    profileDir(uuid).appendingPathComponent("cookies.plist")
  }

  private func localStorageFile(_ uuid: UUID) -> URL {
    profileDir(uuid).appendingPathComponent("localstorage.json")
  }

  func allProfiles() -> [UUID] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: rootDir.path)) ?? []
    return names.compactMap { UUID(uuidString: $0) }
  }

  func store(for uuid: UUID) -> WKWebsiteDataStore {
    if let existing = stores[uuid] {
      return existing
    }
    Self.ensureDirectory(profileDir(uuid))
    let store = WKWebsiteDataStore.nonPersistent()
    stores[uuid] = store
    return store
  }

  func prepare(_ uuid: UUID, completion: @escaping (WKWebsiteDataStore) -> Void) {
    let store = self.store(for: uuid)
    if restored.contains(uuid) {
      completion(store)
      return
    }
    if pending[uuid] != nil {
      pending[uuid]?.append(completion)
      return
    }
    pending[uuid] = [completion]

    let cookies = loadCookies(uuid)
    let group = DispatchGroup()
    for cookie in cookies {
      group.enter()
      store.httpCookieStore.setCookie(cookie) {
        group.leave()
      }
    }
    group.notify(queue: .main) { [weak self] in
      guard let self = self else { return }
      self.restored.insert(uuid)
      let waiters = self.pending.removeValue(forKey: uuid) ?? []
      for waiter in waiters {
        waiter(store)
      }
    }
  }

  func persistCookies(_ uuid: UUID, completion: (() -> Void)? = nil) {
    guard restored.contains(uuid), let store = stores[uuid] else {
      completion?()
      return
    }
    let target = cookieFile(uuid)
    store.httpCookieStore.getAllCookies { cookies in
      let now = Date()
      var list: [[String: Any]] = []
      for cookie in cookies {
        if let exp = cookie.expiresDate, exp <= now {
          continue
        }
        guard let props = cookie.properties else { continue }
        var entry: [String: Any] = [:]
        for (key, value) in props {
          if value is String || value is Date || value is NSNumber {
            entry[key.rawValue] = value
          } else if let arr = value as? [NSNumber] {
            entry[key.rawValue] = arr
          } else if let url = value as? URL {
            entry[key.rawValue] = url.absoluteString
          }
        }
        if cookie.isHTTPOnly {
          entry["HttpOnly"] = "TRUE"
        }
        list.append(entry)
      }
      if let data = try? PropertyListSerialization.data(fromPropertyList: list, format: .binary, options: 0) {
        Self.ensureDirectory(target.deletingLastPathComponent())
        try? data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
      }
      completion?()
    }
  }

  func persistAll() {
    for uuid in restored {
      persistCookies(uuid)
    }
  }

  private func loadCookies(_ uuid: UUID) -> [HTTPCookie] {
    guard let data = try? Data(contentsOf: cookieFile(uuid)),
          let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
          let list = raw as? [[String: Any]] else {
      return []
    }
    let now = Date()
    var result: [HTTPCookie] = []
    for entry in list {
      var props: [HTTPCookiePropertyKey: Any] = [:]
      for (key, value) in entry {
        props[HTTPCookiePropertyKey(key)] = value
      }
      guard let cookie = HTTPCookie(properties: props) else { continue }
      if let exp = cookie.expiresDate, exp <= now {
        continue
      }
      result.append(cookie)
    }
    return result
  }

  func remove(_ uuid: UUID, completion: @escaping (Error?) -> Void) {
    let dir = profileDir(uuid)
    let finish = {
      var removeError: Error? = nil
      if FileManager.default.fileExists(atPath: dir.path) {
        do {
          try FileManager.default.removeItem(at: dir)
        } catch {
          removeError = error
        }
      }
      completion(removeError)
    }
    restored.remove(uuid)
    pending.removeValue(forKey: uuid)
    if let store = stores.removeValue(forKey: uuid) {
      store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {
        finish()
      }
    } else {
      finish()
    }
  }

  func saveLocalStorage(_ uuid: UUID, snapshotJson: String) {
    guard snapshotJson.utf8.count <= Self.maxLocalStorageBytes,
          let data = snapshotJson.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let origin = obj["origin"] as? String,
          !origin.isEmpty,
          let items = obj["items"] as? [String: Any] else {
      return
    }
    let target = localStorageFile(uuid)
    var all: [String: Any] = [:]
    if let existingData = try? Data(contentsOf: target),
       let existing = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
      all = existing
    }
    all[origin] = items
    guard let out = try? JSONSerialization.data(withJSONObject: all),
          out.count <= Self.maxLocalStorageBytes * 2 else {
      return
    }
    Self.ensureDirectory(target.deletingLastPathComponent())
    try? out.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
  }

  func localStorageRestoreScript(_ uuid: UUID) -> String? {
    guard let data = try? Data(contentsOf: localStorageFile(uuid)),
          !data.isEmpty,
          let json = String(data: data, encoding: .utf8),
          (try? JSONSerialization.jsonObject(with: data)) != nil else {
      return nil
    }
    return """
    (function () {
      try {
        var all = \(json);
        var items = all[location.origin];
        if (!items || !window.localStorage || localStorage.length > 0) { return; }
        Object.keys(items).forEach(function (k) {
          if (typeof items[k] === "string") { localStorage.setItem(k, items[k]); }
        });
      } catch (e) {}
    })();
    """
  }
}
