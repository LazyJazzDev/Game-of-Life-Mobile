import Foundation
import Security

// Connectivity decides availability; region only selects a failed-connection hint.
enum OpenAIRegionDecision: String {
  case checking, mainland, unavailable, allowed
  static func evaluate(reachable: Bool, storefront: String?, network: String?) -> Self {
    if reachable { return .allowed }
    return storefront == "CHN" || network == "CN" ? .mainland : .unavailable
  }
}

// Provider metadata contains public endpoints only. Credentials belong to Keychain.
enum AgentProvider: String, CaseIterable, Identifiable {
  case openai, deepseek
  var id: String { rawValue }
  var title: String {
    switch self {
    case .openai: return "OpenAI"
    case .deepseek: return "DeepSeek"
    }
  }
  var baseURL: String {
    switch self {
    case .openai: return "https://api.openai.com/v1"
    case .deepseek: return "https://api.deepseek.com"
    }
  }
  // Reviewed Responses/function-calling options; intersect with this account’s live catalog.
  static let agentModels = ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-5.4-mini"]
  func filterModels(_ ids: [String]) -> [String] {
    self == .openai ? Self.agentModels.filter { ids.contains($0) } : Array(Set(ids)).sorted()
  }
  var keyURL: URL {
    let address: String
    switch self {
    case .openai: address = "https://platform.openai.com/api-keys"
    case .deepseek: address = "https://platform.deepseek.com/api_keys"
    }
    return URL(string: address)!
  }
}

// Persist only explicit user choices, independently for each service provider.
// Version the scope so future changes to the data-sharing terms can ask again.
enum AgentConsentStore {
  private static func key(_ provider: AgentProvider) -> String {
    "agent.consent.v1." + provider.rawValue
  }
  static func read(_ provider: AgentProvider, defaults: UserDefaults = .standard) -> Bool {
    defaults.bool(forKey: key(provider))
  }
  static func save(_ allowed: Bool, for provider: AgentProvider, defaults: UserDefaults = .standard) {
    defaults.set(allowed, forKey: key(provider))
  }
}

enum AgentKeyStore {
  private static let service = "net.lazyjazz.gameoflife.agent"
  private static func query(_ provider: AgentProvider) -> [String: Any] {
    [kSecClass as String: kSecClassGenericPassword,
     kSecAttrService as String: service,
     kSecAttrAccount as String: provider.rawValue]
  }
  static func read(_ provider: AgentProvider) -> String {
    var request = query(provider)
    request[kSecReturnData as String] = true
    request[kSecMatchLimit as String] = kSecMatchLimitOne
    var value: CFTypeRef?
    guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
          let data = value as? Data else { return "" }
    return String(data: data, encoding: .utf8) ?? ""
  }
  // Update in place so a failed write cannot erase an existing working key.
  static func save(_ key: String, for provider: AgentProvider) -> Bool {
    let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
    if value.isEmpty { return delete(provider) }
    let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
      kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
    let status = SecItemUpdate(query(provider) as CFDictionary, attributes as CFDictionary)
    if status == errSecSuccess { return true }
    guard status == errSecItemNotFound else { return false }
    let added = SecItemAdd(query(provider).merging(attributes) { _, new in new } as CFDictionary, nil)
    #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
    if added != errSecSuccess { NSLog("Agent secure storage status: %d", added) }
    #endif
    return added == errSecSuccess
  }
  static func delete(_ provider: AgentProvider) -> Bool {
    let status = SecItemDelete(query(provider) as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }
}

// Keep the Agent's internal conversation format independent of the wire API.
enum OpenAIResponses {
  static func body(model: String, history: [[String:Any]], tools: Any, effort: String) -> [String:Any] {
    var input: [[String:Any]] = []
    for message in history {
      let role=message["role"] as? String ?? "user"
      if role == "tool" {
        input.append(["type":"function_call_output","call_id":message["tool_call_id"] ?? "", "output":message["content"] ?? ""])
      } else {
        if let content=message["content"] as? String, !content.isEmpty {
          input.append(["role":role,"content":content])
        }
        for call in message["tool_calls"] as? [[String:Any]] ?? [] {
          let function=call["function"] as? [String:Any] ?? [:]
          input.append(["type":"function_call","call_id":call["id"] ?? "", "name":function["name"] ?? "", "arguments":function["arguments"] ?? "{}"])
        }
      }
    }
    let functions=(tools as? [[String:Any]] ?? []).compactMap { tool -> [String:Any]? in
      guard var function=tool["function"] as? [String:Any] else { return nil }
      function["type"]="function"; function["strict"]=false
      return function
    }
    var body: [String:Any] = ["model":model,"input":input,"tools":functions,"stream":true,"store":false,
                              "max_output_tokens":model.hasPrefix("gpt-4") ? 8192 : 32768]
    if model.hasPrefix("gpt-5") || model.hasPrefix("gpt-6") || model.hasPrefix("o3") || model.hasPrefix("o4") {
      body["reasoning"]=["effort":effort]
    }
    return body
  }
}
