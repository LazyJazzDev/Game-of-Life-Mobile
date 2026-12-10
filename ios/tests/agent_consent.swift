import Foundation

@main struct Check {
  static func main() {
    let suite = CommandLine.arguments[1]
    let phase = CommandLine.arguments[2]
    let defaults = UserDefaults(suiteName:suite)!
    if phase == "grant" {
      defaults.removePersistentDomain(forName:suite)
      precondition(!AgentConsentStore.read(.deepseek,defaults:defaults))
      precondition(!AgentConsentStore.read(.openai,defaults:defaults))
      AgentConsentStore.save(true,for:.deepseek,defaults:defaults)
      precondition(!AgentConsentStore.read(.openai,defaults:defaults))
      defaults.synchronize()
    } else if phase == "restart-and-revoke" {
      precondition(AgentConsentStore.read(.deepseek,defaults:defaults))
      precondition(!AgentConsentStore.read(.openai,defaults:defaults))
      AgentConsentStore.save(true,for:.openai,defaults:defaults)
      AgentConsentStore.save(false,for:.deepseek,defaults:defaults)
      defaults.synchronize()
    } else if phase == "verify-revocation" {
      precondition(!AgentConsentStore.read(.deepseek,defaults:defaults))
      precondition(AgentConsentStore.read(.openai,defaults:defaults))
      defaults.removePersistentDomain(forName:suite)
      defaults.synchronize()
    } else { fatalError("Unknown test phase") }
    print("PASS consent " + phase)
  }
}
