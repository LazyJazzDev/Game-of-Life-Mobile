import Foundation
@main struct Check {
  static func main() {
    let catalog = ["gpt-4.1", "gpt-4.1-mini", "gpt-6.2-astra-2026-11-01", "gpt-6.2-astra", "gpt-6.2-sol", "gpt-5.4-mini", "gpt-realtime", "gpt-image-1", "o3", "gpt-6.2-astra"]
    precondition(AgentProvider.openai.filterModels(catalog) == ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-5.4-mini"])
    precondition(AgentProvider.openai.filterModels(["gpt-4.1"]).isEmpty)
    precondition(AgentProvider.openai.filterModels(["gpt-5.4-mini"]) == ["gpt-5.4-mini"])
    print("PASS iOS curated model intersection, ordering, duplicate removal and no legacy fallback")
  }
}
