import Foundation

public protocol PreferencesStoring: Sendable {
    func double(forKey key: String) -> Double
    func integer(forKey key: String) -> Int
    func set(_ value: Any?, forKey key: String)
}

public struct UserDefaultsPreferences: PreferencesStoring, @unchecked Sendable {
    private let defaults: UserDefaults
    public init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }
    public func double(forKey key: String) -> Double { defaults.double(forKey: key) }
    public func integer(forKey key: String) -> Int { defaults.integer(forKey: key) }
    public func set(_ value: Any?, forKey key: String) { defaults.set(value, forKey: key) }
}

public final class MemoryPreferences: PreferencesStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    public init() {}
    public func double(forKey key: String) -> Double {
        lock.lock(); defer { lock.unlock() }
        return (values[key] as? NSNumber)?.doubleValue ?? 0
    }
    public func integer(forKey key: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return (values[key] as? NSNumber)?.intValue ?? 0
    }
    public func set(_ value: Any?, forKey key: String) {
        lock.lock(); defer { lock.unlock() }
        values[key] = value
    }
}
