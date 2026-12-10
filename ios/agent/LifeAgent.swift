import SwiftUI
import StoreKit

struct AgentMessage: Identifiable {
  let id = UUID()
  let role: String
  var text: String
}

struct AgentActivity: Identifiable {
  let id = UUID()
  let started = Date()
  var title: String
  var detail = ""
  var finished = false
  var failed = false
}

@MainActor final class LifeAgent: ObservableObject {
  @Published var messages: [AgentMessage] = []
  @Published var canvasBounds = CGRect(x:0,y:0,width:1,height:1)
  @Published var rulerInset: Double = 0
  @Published var progress = ""
  @Published var busy = false
  @Published var liveResponse = ""
  @Published var activities: [AgentActivity] = []
  @Published var startedAt = Date()
  @Published private(set) var provider = AgentProvider(rawValue: UserDefaults.standard.string(forKey:"agent.provider") ?? "") ?? (Locale.preferredLanguages.first?.hasPrefix("zh") == true ? .deepseek : .openai)
  @Published private(set) var models: [String] = []
  @Published var model = ""
  @Published var configurationError = ""
  @Published private(set) var openAIRegion: OpenAIRegionDecision = .checking
  private var storefrontWatch: Task<Void,Never>?
  var providerRestricted: Bool { provider == .openai && openAIRegion != .allowed && !storeSceneEnabled }
  var regionMessage: String {
    switch openAIRegion {
    case .mainland: return text("无法连接 OpenAI。中国大陆地区不支持此服务，请检查网络或使用 DeepSeek。", "Unable to connect to OpenAI. This service is not supported in mainland China. Check your connection or use DeepSeek.")
    case .checking: return text("正在检查服务可用性…", "Checking service availability…")
    default: return text("无法连接 OpenAI，请检查网络后重试，或使用 DeepSeek。", "Unable to connect to OpenAI. Check your connection and retry, or use DeepSeek.")
    }
  }
  var regionReviewScene: Bool {
    #if targetEnvironment(simulator)
    return ProcessInfo.processInfo.environment["GOL_REGION_REVIEW_SCENE"] == "mainland"
    #else
    return false
    #endif
  }
  func checkOpenAIRegion() async -> Bool {
    if regionReviewScene {
      openAIRegion = OpenAIRegionDecision.evaluate(reachable:false, storefront:"CHN", network:nil)
      return false
    }
    // An HTTP response (including 401/429/5xx) proves transport connectivity.
    // Do not misclassify authentication, quota or service errors as region blocks.
    var request = URLRequest(url:URL(string:AgentProvider.openai.baseURL+"/models")!)
    request.timeoutInterval=8
    request.cachePolicy = .reloadIgnoringLocalCacheData
    let session=URLSession(configuration:.ephemeral)
    defer { session.invalidateAndCancel() }
    if let (_, response) = try? await session.data(for:request), response is HTTPURLResponse {
      guard !Task.isCancelled else { return false }
      openAIRegion = .allowed
      return true
    }
    guard !Task.isCancelled else { return false }
    await diagnoseOpenAIConnectionFailure()
    return false
  }
  private func diagnoseOpenAIConnectionFailure() async {
    let storefront = await Storefront.current?.countryCode
    var country: String?
    if storefront != "CHN" {
      var request = URLRequest(url:URL(string:"https://www.cloudflare.com/cdn-cgi/trace")!)
      request.timeoutInterval = 8
      request.cachePolicy = .reloadIgnoringLocalCacheData
      let session = URLSession(configuration:.ephemeral)
      defer { session.invalidateAndCancel() }
      if let (data,response) = try? await session.data(for:request),
         (response as? HTTPURLResponse)?.statusCode == 200,
         let body = String(data:data,encoding:.utf8) {
        country = body.split(separator:"\n").first(where:{$0.hasPrefix("loc=")}).map { String($0.dropFirst(4)) }
      }
    }
    guard !Task.isCancelled else { return }
    openAIRegion = OpenAIRegionDecision.evaluate(reachable:false, storefront:storefront, network:country)
  }
  func recheckRegion() {
    guard !storeSceneEnabled, provider == .openai else { return }
    cancel(); modelRequest?.cancel(); openAIRegion = .checking
    if keyReady { refreshModels() }
    else { modelRequest=Task { _ = await checkOpenAIRegion() } }
  }
  @Published private(set) var keyReady = false
  private var key: String { AgentKeyStore.read(provider) }
  private var modelRequest: Task<Void,Never>?
  private var hasModelFeedback = false
  private var layoutNeedsSave = false
  private var savedLayoutFingerprints = Set<String>()
  private let initialReasoningEffort: String = {
    #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
    if ProcessInfo.processInfo.environment["LONGMARCH_AGENT_EFFORT"] == "low" { return "low" }
    #endif
    return "high"
  }()
  @Published var consent = false
  weak var renderer: DemoRenderer?
  private var task: Task<Void, Never>?
  private var history: [[String: Any]] = []
  private var generation = 0
  let research = AgentResearch()
  private var previewPending: [String:Any]?
  private var previewTask: Task<Void,Never>?
  private var nativeInFlight = 0
  private var taskFinished = false
  private var waitingForUser = false
  @Published var outcome = ""
  private var toolLog: [[String:Any]] = []
  private var chinese: Bool { Locale.preferredLanguages.first?.hasPrefix("zh") == true }
  func text(_ zh: String, _ en: String) -> String { chinese ? zh : en }
  var storeSceneEnabled: Bool {
    #if targetEnvironment(simulator)
    return ProcessInfo.processInfo.environment["GOL_STORE_SCENE"] == "ai-glider"
    #else
    return false
    #endif
  }
  @Published private(set) var storeElapsedSeconds = 8

  // A frozen, credential-free UI snapshot, available only in simulator builds.
  // Use the isolated research preview so screenshot capture cannot alter saves.
  func prepareStoreScene() async throws {
    #if targetEnvironment(simulator)
    guard storeSceneEnabled, let url=Bundle.main.url(forResource:"store-agent-scene",withExtension:"json"),
          let scene=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as? [String:Any],
          let localized=scene[chinese ? "zh" : "en"] as? [String:String],
          let selected=AgentProvider(rawValue:localized["provider"] ?? ""),
          let rle=scene["rle"] as? String else { throw AgentFailure.invalidResponse }
    modelRequest?.cancel(); provider=selected;model=localized["model"] ?? "";models=[model]
    consent=false;keyReady=false;configurationError=""
    storeElapsedSeconds=scene["elapsedSeconds"] as? Int ?? 8
    messages=[AgentMessage(role:"user",text:localized["prompt"] ?? ""),
              AgentMessage(role:"assistant",text:localized["reply"] ?? "")]
    progress=localized["progress"] ?? "";busy=true
    activities=[AgentActivity(title:progress)]
    var reply=""
    for _ in 0..<100 {
      if renderer != nil {
        reply=try await native(["action":"preview","rle":rle])
        if let result=(try? JSONSerialization.jsonObject(with:Data(reply.utf8))) as? [String:Any], result["ok"] as? Bool == true { break }
      }
      try await Task.sleep(for:.milliseconds(100))
    }
    let evidence:[String:Any] = ["fixture":true,"networkRequests":0,"provider":provider.rawValue,
      "model":model,"language":chinese ? "zh" : "en","previewResult":reply,"elapsedSeconds":storeElapsedSeconds]
    let proof=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("StoreScene.json")
    try JSONSerialization.data(withJSONObject:evidence,options:.prettyPrinted).write(to:proof,options:.atomic)
    #endif
  }

  init() {
    if storeSceneEnabled { return }
    #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
    // Explicit development-only, one-shot import through the app data container.
    // Never package this file or include a credential in launch arguments/logs.
    let diagnostic = FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("AgentProviderTest.json")
    if let data=try? Data(contentsOf:diagnostic) {
      defer { try? FileManager.default.removeItem(at:diagnostic) }
      if let value=(try? JSONSerialization.jsonObject(with:data)) as? [String:String],
         let raw=value["provider"], let selected=AgentProvider(rawValue:raw), let secret=value["key"],
         AgentKeyStore.save(secret,for:selected) {
        provider=selected
        UserDefaults.standard.set(raw,forKey:"agent.provider")
        if let model=value["model"] { UserDefaults.standard.set(model,forKey:"agent.model."+raw) }
      }
    }
    #endif
    keyReady = !key.isEmpty
    consent = AgentConsentStore.read(provider)
    model = UserDefaults.standard.string(forKey:"agent.model."+provider.rawValue) ?? ""
    if keyReady { refreshModels() }
    else if provider == .openai { modelRequest=Task { _ = await checkOpenAIRegion() } }
    if regionReviewScene { provider = .openai; recheckRegion() }
    storefrontWatch=Task { [weak self] in
      for await _ in Storefront.updates {
        guard !Task.isCancelled else { return }
        self?.recheckRegion()
      }
    }
    research.visualChanged = { [weak self] frame in self?.queuePreview(frame) }
    #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
    if ProcessInfo.processInfo.environment["LONGMARCH_PREVIEW_SELFTEST"] == "1" {
      Task {
        while renderer == nil { try? await Task.sleep(for:.milliseconds(100)) }
        try? await Task.sleep(for:.seconds(2))
        busy=true;progress=text("验证原生研究画布…","Checking native research canvas…")
        do {
          let result=try await research.script("let cells=[[0,0],[1,0],[2,0]]; for(let i=0;i<40;i++){ cells=life.evolve(cells,1);const until=Date.now()+500;while(Date.now()<until){} }return {population:cells.length};")
          NSLog("Preview selftest: %@",String(describing:result))
        } catch { NSLog("Preview selftest error: %@",error.localizedDescription) }
        endPreview();busy=false
      }
    }
    if ProcessInfo.processInfo.environment["LONGMARCH_RESEARCH_RECOVERY_SELFTEST"] == "1" {
      Task {
        let result:[String:Any]
        do {
          let invalid=try await research.script("return new Map([['value',1]])")
          _ = research.write("recovery_probe","retained")
          // Exercise the same invalidation path as a WebKit process termination.
          research.webViewWebContentProcessDidTerminate(research.web)
          let healthy=try await research.script("return {document:documents.work_recovery_probe,value:2}")
          result=["invalid":invalid,"after_invalidation":healthy,"simulated_invalidation":true]
        } catch { result=["ok":false,"error":error.localizedDescription] }
        let output=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("ResearchRecoverySelftest.json")
        try? JSONSerialization.data(withJSONObject:result,options:.prettyPrinted).write(to:output)
      }
    }
    if let code=ProcessInfo.processInfo.environment["LONGMARCH_RESEARCH_SELFTEST"] {
      Task {
        let result:[String:Any]
        do {
          let raw=try await execute("research_script",["code":code,"language":"python"])
          result=(try JSONSerialization.jsonObject(with:Data(raw.utf8))) as? [String:Any] ?? ["ok":false]
        }
        catch { result=["ok":false,"error":error.localizedDescription] }
        let output=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("ResearchSelftest.json")
        try? JSONSerialization.data(withJSONObject:result,options:.prettyPrinted).write(to:output)
      }
    }
    #endif

  }

  var available: Bool { keyReady && !model.isEmpty && !providerRestricted }

  func selectProvider(_ value: AgentProvider) {
    guard value != provider else { return }
    cancel(); modelRequest?.cancel()
    provider=value; consent=AgentConsentStore.read(value); history=[]; models=[]; configurationError=""
    if value == .openai { openAIRegion = .checking }
    UserDefaults.standard.set(value.rawValue,forKey:"agent.provider")
    model=UserDefaults.standard.string(forKey:"agent.model."+value.rawValue) ?? ""
    keyReady = !key.isEmpty
    if keyReady { refreshModels() }
    else if value == .openai { modelRequest=Task { _ = await checkOpenAIRegion() } }
  }
  func selectModel(_ value: String) {
    guard value != model else { return }
    cancel(); history=[]; model=value
    UserDefaults.standard.set(value,forKey:"agent.model."+provider.rawValue)
  }
  func setConsent(_ allowed: Bool) {
    AgentConsentStore.save(allowed, for:provider)
    consent=allowed
    if !allowed { cancel() }
  }
  func saveKey(_ value: String) -> Bool {
    guard !providerRestricted else { return false }
    guard AgentKeyStore.save(value,for:provider) else {
      configurationError=text("无法安全保存密钥，请重试。","Could not securely save the key. Please retry."); return false
    }
    cancel(); history=[]; keyReady = !key.isEmpty; configurationError=""
    if keyReady { refreshModels() }
    return true
  }
  func deleteKey() {
    guard AgentKeyStore.delete(provider) else {
      configurationError=text("删除密钥失败，请重试。","Could not delete the key. Please retry."); return
    }
    setConsent(false)
    modelRequest?.cancel(); keyReady=false; models=[]; model=""; history=[]
  }
  func refreshModels() {
    guard !storeSceneEnabled else { return }
    modelRequest?.cancel()
    let selected=provider, credential=key
    modelRequest=Task {
      do {
        if selected == .openai, !(await checkOpenAIRegion()) { return }
        try Task.checkCancellation()
        guard provider == selected else { return }
        var request=URLRequest(url:URL(string:selected.baseURL+"/models")!)
        request.timeoutInterval=30
        request.setValue("Bearer \(credential)",forHTTPHeaderField:"Authorization")
        let (data,response)=try await URLSession.shared.data(for:request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw AgentFailure.http((response as? HTTPURLResponse)?.statusCode ?? 0) }
        let object=try JSONSerialization.jsonObject(with:data) as? [String:Any]
        let entries=object?["data"] as? [[String:Any]] ?? []
        let ids = selected.filterModels(entries.compactMap { $0["id"] as? String })
        try Task.checkCancellation()
        guard provider == selected else { return }
        models=ids
        if !ids.contains(model) {
          let preferred = selected == .deepseek ? ["deepseek-flash"] : ["gpt-6.2-astra", "gpt-6.2-sol", "gpt-5.4"]
          model = preferred.first(where:ids.contains) ?? ids.last ?? ""
        }
        UserDefaults.standard.set(model,forKey:"agent.model."+selected.rawValue)
        configurationError=ids.isEmpty ? text("此密钥没有可用的对话模型。","No chat models are available for this key.") : ""
      } catch {
        guard !Task.isCancelled, provider == selected else { return }
        if selected == .openai, (error as NSError).domain == NSURLErrorDomain {
          await diagnoseOpenAIConnectionFailure()
          guard !Task.isCancelled, provider == selected else { return }
          configurationError=regionMessage
        } else {
          configurationError=text("获取模型列表失败，请检查密钥及网络。","Could not load models. Check your key and connection.")
        }
      }
    }
  }

  private func recoverHistory() {
    var index=0
    while index<history.count {
      guard let calls=history[index]["tool_calls"] as? [[String:Any]], !calls.isEmpty else { index += 1;continue }
      var pending=Set(calls.compactMap { $0["id"] as? String })
      var next=index+1
      while next<history.count, history[next]["role"] as? String == "tool" {
        if let id=history[next]["tool_call_id"] as? String { pending.remove(id) }
        next += 1
      }
      if !pending.isEmpty {
        history=Array(history.prefix(index))
        history.append(["role":"user","content":text("上一次运行在一批工具执行期间中断。原始请求和此前完成的工作仍保留在会话中。部分被中断的操作可能已经生效；重复编辑前先检查当前状态。已保留的研究文档仍然可用。","The previous run was interrupted during a tool batch. The original request and earlier completed work remain in this conversation. Some interrupted actions may already have taken effect; inspect current state before repeating any edits. Retained research documents remain available.")])
        return
      }
      index=next
    }
  }

  func cancel() {
    renderer?.cancelAgentConfirmation()
    let wasBusy=busy
    if !liveResponse.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { messages.append(AgentMessage(role:"assistant",text:liveResponse)) }
    generation += 1
    renderer?.agentCommand("{\"action\":\"view_stop\",\"value\":0}") { _ in }
    endPreview();research.hide()
    task?.cancel(); task=nil; busy=false
    if wasBusy { progress=text("已停止", "Stopped");outcome=progress }
    liveResponse=""
    if let last=activities.indices.last, !activities[last].finished { activities[last].finished=true;activities[last].detail=text("已停止","Stopped") }
    // Retain the objective and completed work, but never send an incomplete tool chain.
    recoverHistory()
    saveTrace()
  }

  func send(_ input: String) {
    guard !storeSceneEnabled else { return }
    let input=input.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !busy, !input.isEmpty, available, consent else { return }
    recoverHistory()
    savedLayoutFingerprints.removeAll()
    messages.append(AgentMessage(role:"user",text:input));busy=true;outcome=""
    taskFinished=false;waitingForUser=false;hasModelFeedback=false
    liveResponse="";activities=[];startedAt=Date();progress=text("已收到你的任务，正在连接 Agent…","Task received. Connecting to the Agent…")
    messages.append(AgentMessage(role:"assistant",text:progress))
    generation += 1
    let current=generation
    saveTrace()
    task=Task {
      var failed=false
      do { try await run(input) }
      catch is CancellationError { }
      catch {
        failed=true
        if current==generation {
          messages.append(AgentMessage(role:"assistant",text:text("请求未完成：", "Request failed: ")+error.localizedDescription))
          recoverHistory()
        }
      }
      if current==generation {
        liveResponse=""
        if let last=activities.indices.last, !activities[last].finished { activities[last].finished=true;activities[last].failed=failed }
        endPreview();research.hide()
        busy=false;progress=failed ? text("请求失败", "Request failed") : waitingForUser ? text("等待你的信息", "Waiting for your input") : hasModelFeedback ? progress : text("已完成", "Finished");outcome=progress;task=nil
        saveTrace()
        #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
          if ProcessInfo.processInfo.environment["LONGMARCH_AGENT_SMOKE"] != nil {
            let file=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("AgentSmoke.json")
            let proof:[String:Any] = ["model":model,"reasoning_effort":initialReasoningEffort,"tools":toolLog,"messages":messages.map{["role":$0.role,"text":$0.text]}]
            try? JSONSerialization.data(withJSONObject:proof,options:.prettyPrinted).write(to:file)
          }
        #endif
      }
    }
  }

  private func saveTrace() {
    #if targetEnvironment(simulator) || GOL_AGENT_DIAGNOSTICS
    if ProcessInfo.processInfo.environment["LONGMARCH_AGENT_SMOKE"] != nil {
      let file=FileManager.default.urls(for:.documentDirectory,in:.userDomainMask)[0].appendingPathComponent("AgentProgress.json")
      let proof:[String:Any] = ["model":model,"reasoning_effort":initialReasoningEffort,"tools":toolLog,"messages":messages.map{["role":$0.role,"text":$0.text]},"busy":busy]
      try? JSONSerialization.data(withJSONObject:proof,options:.prettyPrinted).write(to:file,options:.atomic)
    }
    #endif
  }

  private func run(_ input: String) async throws {
    if history.isEmpty {
      let language = chinese ? "zh" : "en"
      guard let promptURL=Bundle.main.url(forResource:"agent-system-"+language,withExtension:"txt") else { throw AgentFailure.invalidResponse }
      history=[["role":"system","content":try String(contentsOf:promptURL,encoding:.utf8)]]
    }
    history.append(["role":"user","content":input])
    let url=Bundle.main.url(forResource:"agent-tools",withExtension:"json")!
    let tools=try JSONSerialization.jsonObject(with:Data(contentsOf:url))
    var reasoningEffort=initialReasoningEffort
    while true {
      try Task.checkCancellation()
      activities.append(AgentActivity(title:text("模型回复", "Model response")))
      let response: [String:Any]
      do {
        response=try await completion(tools,reasoningEffort:reasoningEffort)
        reasoningEffort=initialReasoningEffort
      }
      catch AgentFailure.truncated {
        reasoningEffort="low"
        liveResponse=""
        if let last=activities.indices.last { activities[last].finished=true;activities[last].failed=true;activities[last].detail=text("回复过长，正在拆分后继续","Response too long; continuing with smaller steps") }
        history.append(["role":"user","content":text("上一条回复超过输出限制，未执行任何不完整的工具调用。继续原始任务，用 research_write 将代码拆为小型可复用模块；不要在每次调用中重复整个长程序。现在推进一个具体的小步骤。","The previous response exceeded the output limit and no incomplete tool call was executed. Continue the original task. Break code into small reusable modules using research_write; do not repeat a huge program in each call. Emit one small concrete step now.")])
        saveTrace()
        continue
      }
      try Task.checkCancellation()
      if let last=activities.indices.last { activities[last].finished=true }
      history.append(response)
      liveResponse=""
      if let content=response["content"] as? String, !content.isEmpty {
        messages.append(AgentMessage(role:"assistant",text:content));updateBrief(content)
      }
      guard let calls=response["tool_calls"] as? [[String:Any]], !calls.isEmpty else {
        history.append(["role":"user","content":text("对照实际成功的工具结果检查原始请求。如果仍有未实现或未验证的内容，立即继续下一步具体工作。选择实现方法、开展常规研究或分步推进已获授权，不要询问是否继续或是否接受缩减范围。一次检索失败或有限的碰撞扫描不能证明不可能。声称资料不存在前，通过 research_find 搜索完整的保留文档和仓库索引。只有所有要求都满足时才能调用 task_complete；仅在确实缺少用户特有信息或需要破坏性操作确认时调用 task_wait。","Audit the original request against your actual successful tool results. If anything remains unimplemented or unverified, continue with the next concrete step now. Choosing an engineering approach or proceeding through smaller milestones is already authorized; do not ask me to approve ordinary research or a reduced scope. A failed search or a small collision scan does not establish impossibility. Search complete retained documents and repository indexes with research_find before claiming resources are absent. Call task_complete only when all requirements are met, or task_wait only for genuinely missing user-specific information or destructive confirmation.")])
        saveTrace();continue
      }
      for call in calls {
        try Task.checkCancellation()
        guard let id=call["id"] as? String, let function=call["function"] as? [String:Any],
          let name=function["name"] as? String, let raw=function["arguments"] as? String,
          let data=raw.data(using:.utf8) else { throw AgentFailure.invalidResponse }
        activities.append(AgentActivity(title:toolLabel(name)))
        let activityIndex=activities.count-1
        let result: String
        do {
          guard let args=try JSONSerialization.jsonObject(with:data) as? [String:Any] else { throw AgentFailure.invalidResponse }
          if let brief=args["work_brief"] as? String, !brief.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty { reportBrief(brief) }
          if let url=args["url"] as? String { activities[activityIndex].detail=url }
          else if let document=args["document"] as? String { activities[activityIndex].detail=document }
          else if let template=args["name"] as? String { activities[activityIndex].detail=template }
          if name == "research_script", (args["code"] as? String ?? "").contains("life.evolve") {
            activities[activityIndex].title=text("正在演化并验证结构…","Evolving and verifying the structure…")
          }
          result=try await execute(name,args)
        } catch { result=String(decoding:try JSONSerialization.data(withJSONObject:["ok":false,"error":error.localizedDescription]),as:UTF8.self) }
        try Task.checkCancellation()
        activities[activityIndex].finished=true
        if let data=result.data(using:.utf8), let object=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] {
          activities[activityIndex].failed=object["ok"] as? Bool == false
          if let error=object["error"] as? String { activities[activityIndex].detail=error }
          else if let status=object["status"] as? Int { activities[activityIndex].detail="HTTP \(status)" }
          else if let document=object["document"] as? String, let length=object["length"] as? Int { activities[activityIndex].detail="\(document) · \(length) "+text("字符","characters") }
          else if let population=object["population"] { activities[activityIndex].detail=text("活细胞：","Live cells: ")+String(describing:population) }
        }
        toolLog.append(["name":name,"arguments":raw,"result":result])
        history.append(["role":"tool","tool_call_id":id,"content":result])
        saveTrace()
        if taskFinished { return }
      }
    }
  }

  private func updateBrief(_ value:String) {
    let sentence=value.trimmingCharacters(in:.whitespacesAndNewlines).components(separatedBy:CharacterSet(charactersIn:"。！？!?\n")).first ?? ""
    if !sentence.isEmpty { hasModelFeedback=true;progress=String(sentence.prefix(160)) }
  }
  private func reportBrief(_ value:String) {
    let brief=value.trimmingCharacters(in:.whitespacesAndNewlines)
    updateBrief(brief)
    if messages.last?.role != "assistant" || messages.last?.text.trimmingCharacters(in:.whitespacesAndNewlines) != brief {
      messages.append(AgentMessage(role:"assistant",text:brief))
    }
  }

  private func toolLabel(_ name:String)->String {
    switch name {
    case "research_fetch":return text("正在读取公开资料…","Reading public sources…")
    case "research_write":return text("正在保存研究程序与笔记…","Saving research code and notes…")
    case "research_read":return text("正在查看文档…","Reading a document…")
    case "research_script":return text("正在执行研究脚本…","Running a research script…")
    case "template_from_document":return text("正在导入研究图样…","Importing researched pattern…")
    case "pattern_search":return text("正在查找已知结构…", "Finding known patterns…")
    case "template_save","template_compose":return text("正在保存和组合图样模板…", "Saving and composing templates…")
    case "template_list","template_info":return text("正在查看图样模板…", "Inspecting templates…")
    case "canvas_summary":return text("正在核验画布结构…", "Verifying canvas structure…")
    case "canvas_fit":return text("正在适配结构视野…", "Fitting the structure…")
    case "template_place","pattern_place","canvas_edit":return text("正在绘制细胞结构…", "Editing cells…")
    case "canvas_read","canvas_state":return text("正在读取画布…", "Reading canvas…")
    case "canvas_control":return text("正在执行画布操作…", "Applying canvas operation…")
    default:return text("正在查询研究资料…", "Looking up research sources…")
    }
  }

  private func completion(_ tools:Any, reasoningEffort:String) async throws -> [String:Any] {
    if provider == .openai, !(await checkOpenAIRegion()) {
      throw NSError(domain:"AgentRegion",code:1,userInfo:[NSLocalizedDescriptionKey:regionMessage])
    }
    try Task.checkCancellation()
    var request=URLRequest(url:URL(string:provider.baseURL+(provider == .openai ? "/responses" : "/chat/completions"))!)
    request.httpMethod="POST"
    // No practical reasoning deadline; connection setup is guarded separately.
    let configuration=URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest=TimeInterval(Int32.max)
    configuration.timeoutIntervalForResource=TimeInterval(Int32.max)
    request.timeoutInterval=TimeInterval(Int32.max)
    let session=URLSession(configuration:configuration)
    var connected=false,accepted=false,connectionExpired=false
    let connectionWatch=Task { @MainActor in
      do { try await Task.sleep(for:.seconds(30)) } catch { return }
      if !connected { connectionExpired=true;session.invalidateAndCancel() }
    }
    defer { connectionWatch.cancel();session.invalidateAndCancel() }
    if !hasModelFeedback { progress=text("正在连接 Agent 服务…","Connecting to the Agent service…") }
    request.setValue("Bearer \(key)",forHTTPHeaderField:"Authorization")
    request.setValue("application/json",forHTTPHeaderField:"Content-Type")
    // Keep tool-call chains intact, but retire large old outputs once sources
    // and authored helpers are available through the research workspace.
    if try JSONSerialization.data(withJSONObject:history).count > 384*1024 {
      for i in history.indices where i > 0 && i < history.count-8 {
        if history[i]["role"] as? String == "tool", let text=history[i]["content"] as? String, text.count>1800 {
          history[i]["content"]=String(text.prefix(1400))+"\n[Older output abbreviated; use research_read/script to inspect retained workspace documents. Artifact names and full trace are preserved.]"
        }
      }
    }
    let historySize=try JSONSerialization.data(withJSONObject:history).count
    guard historySize <= 2*1024*1024 else { throw AgentFailure.contextLimit }
    var body: [String:Any] = ["model":model,"messages":history,"tools":tools,"stream":true]
    if provider == .deepseek {
      body["thinking"]=["type":"enabled"]; body["reasoning_effort"]=reasoningEffort; body["max_tokens"]=32768
    } else {
      body=OpenAIResponses.body(model:model,history:history,tools:tools,effort:reasoningEffort)
    }
    request.httpBody=try JSONSerialization.data(withJSONObject:body)
    do {
    let (bytes,response)=try await session.bytes(for:request)
    connected=true;connectionWatch.cancel()
    if !hasModelFeedback { progress=text("已连接，等待服务端接收任务…","Connected; waiting for the server to accept the task…") }
    guard let http=response as? HTTPURLResponse, http.statusCode==200 else {
      throw AgentFailure.http((response as? HTTPURLResponse)?.statusCode ?? 0)
    }
    var content="",reasoning=""
    var lastUIUpdate=Date.distantPast
    var calls: [Int:[String:Any]]=[:]
    var finished=false
    for try await line in bytes.lines {
      try Task.checkCancellation()
      guard line.hasPrefix("data: ") else { continue }
      let raw=String(line.dropFirst(6))
      if raw=="[DONE]" { finished=true;break }
      guard let data=raw.data(using:.utf8),let event=try JSONSerialization.jsonObject(with:data) as? [String:Any] else { continue }
      if provider == .openai {
        accepted=true
        let type=event["type"] as? String ?? ""
        if type == "response.output_text.delta", let part=event["delta"] as? String {
          content+=part; updateBrief(content)
          if Date().timeIntervalSince(lastUIUpdate)>0.1 { liveResponse=content;lastUIUpdate=Date() }
        }
        if type == "response.incomplete" { throw AgentFailure.truncated }
        if type == "response.failed" || type == "error" { throw AgentFailure.invalidResponse }
        if type == "response.completed" {
          guard let response=event["response"] as? [String:Any], response["status"] as? String == "completed" else { throw AgentFailure.invalidResponse }
          for item in response["output"] as? [[String:Any]] ?? [] where item["type"] as? String == "function_call" {
            guard let id=item["call_id"] as? String, let name=item["name"] as? String,
                  let arguments=item["arguments"] as? String else { throw AgentFailure.invalidResponse }
            calls[calls.count]=["id":id,"type":"function","function":["name":name,"arguments":arguments]]
          }
          finished=true
        }
        if content.utf8.count > 256*1024 { throw AgentFailure.truncated }
        continue
      }
      guard let choices=event["choices"] as? [[String:Any]],let choice=choices.first,
        let delta=choice["delta"] as? [String:Any] else { continue }
      if !accepted {
        accepted=true
        if !hasModelFeedback { progress=text("服务端已接收，正在等待推理结果…","Server accepted the request; waiting for reasoning…") }
      }
      if let reason=delta["reasoning_content"] as? String { reasoning+=reason }
      if let part=delta["content"] as? String {
        content+=part;updateBrief(content)
        if Date().timeIntervalSince(lastUIUpdate)>0.1 { liveResponse=content;lastUIUpdate=Date() }
      }
      if let changes=delta["tool_calls"] as? [[String:Any]] {
        for change in changes {
          let index=change["index"] as? Int ?? 0
          var call=calls[index] ?? ["type":"function","function":["name":"","arguments":""]]
          if let id=change["id"] { call["id"]=id }
          var fn=call["function"] as! [String:String]
          if let f=change["function"] as? [String:Any] {
            if let n=f["name"] as? String { fn["name",default:""]+=n }
            if let a=f["arguments"] as? String { fn["arguments",default:""]+=a }
          }
          call["function"]=fn;calls[index]=call
          if fn["name"] == "research_script" || fn["name"] == "research_write" {
            if let last=activities.indices.last {
              activities[last].detail="\((fn["arguments"] ?? "").utf8.count / 1024) KB"
            }
          }
        }
      }
      if let reason=choice["finish_reason"] as? String, reason=="length" { throw AgentFailure.truncated }
      if content.utf8.count+reasoning.utf8.count > 256*1024 { throw AgentFailure.truncated }
    }
    guard finished else { throw AgentFailure.invalidResponse }
    liveResponse=content
    var result: [String:Any] = ["role":"assistant","content":content]
    if provider == .deepseek { result["reasoning_content"]=reasoning }
    if !calls.isEmpty { result["tool_calls"]=calls.keys.sorted().compactMap { calls[$0] } }
    return result
    } catch {
      if Task.isCancelled { throw CancellationError() }
      if connectionExpired || (error as NSError).domain == NSURLErrorDomain {
        if provider == .openai && !connected {
          await diagnoseOpenAIConnectionFailure()
          try Task.checkCancellation()
          throw NSError(domain:"AgentConnection",code:1,userInfo:[NSLocalizedDescriptionKey:regionMessage])
        }
        throw AgentFailure.transport(connected:connected,accepted:accepted)
      }
      throw error
    }
  }

  private func native(_ args:[String:Any]) async throws -> String {
    try Task.checkCancellation()
    guard let renderer else { throw AgentFailure.canvas }
    let data=try JSONSerialization.data(withJSONObject:args)
    nativeInFlight += 1
    defer { nativeInFlight -= 1 }
    let result:String = await withCheckedContinuation { continuation in
      renderer.agentCommand(String(decoding:data,as:UTF8.self)) { continuation.resume(returning:$0) }
    }
    try Task.checkCancellation()
    if let action=args["action"] as? String, ["template_save","template_info","template_compose"].contains(action),
      let object=(try? JSONSerialization.jsonObject(with:Data(result.utf8))) as? [String:Any], object["ok"] as? Bool == true,
      let name=args["name"] as? String, name.range(of:"^[A-Za-z0-9_-]+$",options:.regularExpression) != nil {
      previewTask?.cancel();previewTask=nil;previewPending=nil
      let data=try JSONSerialization.data(withJSONObject:["action":"preview_template","name":name])
      renderer.agentCommand(String(decoding:data,as:UTF8.self)) { reply in if reply.contains("false") { NSLog("Agent preview failed: %@",reply) } }
    }
    return result
  }

  private func queuePreview(_ frame:[String:Any]) {
    guard busy, frame["rle"] is String else { return }
    previewPending=frame
    guard previewTask == nil else { return }
    let current=generation
    previewTask=Task { @MainActor in
      do {
        repeat { try await Task.sleep(for:.milliseconds(100)) } while nativeInFlight > 0
        try Task.checkCancellation()
        guard busy, current==generation, let frame=previewPending, let rle=frame["rle"] as? String else { return }
        previewPending=nil;previewTask=nil
        let data=try JSONSerialization.data(withJSONObject:["action":"preview","rle":rle])
        renderer?.agentCommand(String(decoding:data,as:UTF8.self)) { reply in if reply.contains("false") { NSLog("Agent preview failed: %@",reply) } }
      } catch { }
    }
  }
  private func endPreview() {
    previewTask?.cancel();previewTask=nil;previewPending=nil
    renderer?.agentCommand("{\"action\":\"preview_end\"}") { _ in }
  }

  private func execute(_ name:String,_ args:[String:Any]) async throws -> String {
    try Task.checkCancellation()
    if name.hasPrefix("canvas_") || name == "template_place" { endPreview();research.hide() }
    let result = try await performTool(name,args)
    if let object = (try? JSONSerialization.jsonObject(with:Data(result.utf8))) as? [String:Any], object["ok"] as? Bool == true {
      if ["canvas_edit","template_place"].contains(name) { layoutNeedsSave = true }
      if name == "canvas_save" {
        layoutNeedsSave = false
        if let fingerprint=object["layout_fingerprint"] as? String, !fingerprint.isEmpty { savedLayoutFingerprints.insert(fingerprint) }
      }
      if name == "canvas_control", let action=args["action"] as? String, ["reset","randomize"].contains(action) { layoutNeedsSave = false }
    }
    return result
  }

  private func performTool(_ name:String,_ args:[String:Any]) async throws -> String {
    if name == "task_complete" {
      if layoutNeedsSave && !savedLayoutFingerprints.isEmpty {
        let current=try await execute("canvas_fingerprint",[:])
        if let object=(try? JSONSerialization.jsonObject(with:Data(current.utf8))) as? [String:Any],
          object["ok"] as? Bool == true, let fingerprint=object["layout_fingerprint"] as? String,
          savedLayoutFingerprints.contains(fingerprint) { layoutNeedsSave=false }
      }
      if layoutNeedsSave { return "{\"ok\":false,\"error\":\"layout_save_required\",\"next_action\":\"Choose a layout name and call canvas_save. If name_exists, rename and retry. Then call task_complete.\"}" }
      let completionEvidence = args["evidence"] as? [String] ?? (args["evidence"] as? String).map { [$0] }
      guard let summary=args["summary"] as? String, !summary.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, let evidence=completionEvidence, !evidence.isEmpty, evidence.allSatisfy({ !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }) else { return "{\"ok\":false,\"error\":\"invalid_completion\",\"next_action\":\"Provide summary as a nonempty string and evidence as a nonempty array of nonempty strings, each citing a successful tool result for a requirement.\"}" }
      messages.append(AgentMessage(role:"assistant",text:summary));updateBrief(summary);taskFinished=true
      return "{\"ok\":true,\"completed\":true}"
    }
    if name == "task_wait" {
      guard let question=args["question"] as? String, !question.isEmpty, let reason=args["reason"] as? String,
        ["missing_user_information","destructive_confirmation"].contains(reason) else { throw AgentFailure.invalidResponse }
      messages.append(AgentMessage(role:"assistant",text:question));taskFinished=true;waitingForUser=true
      return "{\"ok\":true,\"waiting_for_user\":true}"
    }
    if name == "pattern_search" {
      let query = (args["query"] as? String ?? "").lowercased()
      let matches = BuiltinPattern.all.filter { query.isEmpty || ($0.name + " " + $0.category + " " + ($0.speed ?? "")).lowercased().contains(query) }
      let offset = max(0,args["offset"] as? Int ?? 0)
      let page = matches.dropFirst(offset).prefix(50).map { ["name":$0.name,"category":$0.category,"width":$0.width,"height":$0.height] as [String:Any] }
      return String(decoding:try JSONSerialization.data(withJSONObject:["ok":true,"source":"builtin","total":matches.count,"offset":offset,"patterns":page]),as:UTF8.self)
    }
    if name == "pattern_get" || name == "pattern_import" {
      guard let requested=args["name"] as? String, let pattern=BuiltinPattern.all.first(where: { $0.name.caseInsensitiveCompare(requested) == .orderedSame }) else {
        return "{\"ok\":false,\"error\":\"pattern_not_found\"}"
      }
      let rle="x = \(pattern.width), y = \(pattern.height), rule = B3/S23\n" + pattern.rle
      if name == "pattern_import" { return try await native(["action":"template_save","name":args["template_name"] as? String ?? "","rle":rle]) }
      return String(decoding:try JSONSerialization.data(withJSONObject:["ok":true,"source":"builtin","name":pattern.name,"category":pattern.category,"rle":rle]),as:UTF8.self)
    }
    if name == "research_search" {
      let value=try await research.search(args["query"] as? String ?? "")
      return String(decoding:try JSONSerialization.data(withJSONObject:value),as:UTF8.self)
    }
    if name == "research_find" {
      let value=research.find(args["query"] as? String ?? "",args["document"] as? String ?? "")
      return String(decoding:try JSONSerialization.data(withJSONObject:value),as:UTF8.self)
    }
    if name=="knowledge_sources" {
      let url = Bundle.main.url(forResource: "knowledge-sources", withExtension: "json")!
      return try String(contentsOf: url, encoding: .utf8)
    }
    if name == "research_fetch" {
      let value=try await research.fetch(args["url"] as? String ?? "")
      return String(decoding:try JSONSerialization.data(withJSONObject:value),as:UTF8.self)
    }
    if name == "research_write" {
      let value=research.write(args["name"] as? String ?? "",args["content"] as? String ?? "")
      return String(decoding:try JSONSerialization.data(withJSONObject:value),as:UTF8.self)
    }
    if name == "research_read" {
      let value=research.read(args["document"] as? String ?? "",args["offset"] as? Int ?? 0,args["length"] as? Int ?? 12000)
      return String(decoding:try JSONSerialization.data(withJSONObject:value),as:UTF8.self)
    }
    if name == "template_from_document" {
      guard let text=research.content(args["document"] as? String ?? "") else { throw AgentFailure.invalidResponse }
      return try await native(["action":"template_save","name":args["name"] as? String ?? "","rle":text])
    }
    if name == "research_script" {
      let execution=try await research.script(args["code"] as? String ?? "",language:args["language"] as? String ?? "javascript")
      guard execution["ok"] as? Bool == true, let value=execution["value"] as? [String:Any] else {
        return String(decoding:try JSONSerialization.data(withJSONObject:execution),as:UTF8.self)
      }
      var saves:[Any]=[]
      var allSaved=true
      if let templates=value["templates"] as? [[String:Any]] {
        guard templates.count <= 64 else { throw AgentFailure.truncated }
        for template in templates {
          try Task.checkCancellation()
          let raw=try await native(["action":"template_save","name":template["name"] as? String ?? "","rle":template["rle"] as? String ?? ""])
          let saved=(try? JSONSerialization.jsonObject(with:Data(raw.utf8))) as? [String:Any] ?? ["ok":false,"error":"invalid_native_response"]
          allSaved = allSaved && (saved["ok"] as? Bool == true)
          saves.append(saved)
        }
      }
      var summary=value
      summary.removeValue(forKey:"templates")
      let response:[String:Any] = ["ok":allSaved,"result":value["result"] ?? summary,"template_results":saves,"output":execution["output"] ?? ""]
      let data=try JSONSerialization.data(withJSONObject:response)
      guard data.count <= 48000 else { throw AgentFailure.truncated }
      return String(decoding:data,as:UTF8.self)
    }
    var payload=args
    switch name {
    case "canvas_state":payload=["action":"state"]
    case "canvas_control":break
    case "canvas_read":payload["action"]="read"
    case "canvas_edit":payload["action"]="edit"
    case "canvas_summary":payload["action"]="summary"
    case "canvas_fit":payload["action"]="fit"
    case "template_save","template_list","template_info","template_compose","template_place","canvas_save","canvas_fingerprint":payload["action"]=name
    default:throw AgentFailure.invalidResponse
    }
    return try await native(payload)
  }
}

enum AgentFailure: LocalizedError {
  case http(Int),invalidResponse,truncated,canvas,contextLimit
  case transport(connected:Bool,accepted:Bool)
  var errorDescription:String? {
    let zh=Locale.preferredLanguages.first?.hasPrefix("zh") == true
    switch self {
    case .transport(let connected,let accepted):
      if accepted { return zh ? "与 Agent 的连接已中断，任务记录已保留；这不表示推理失败，请重试继续。" : "The Agent connection was interrupted. Task history is retained; reasoning has not been marked as failed. Retry to continue." }
      return connected ? (zh ? "已连接服务，但尚未收到任务接收确认，连接随后中断。请重试。" : "Connected, but the connection ended before task acceptance was confirmed. Please retry.") : (zh ? "未能连接 Agent 服务，请检查网络后重试。" : "Could not connect to the Agent service. Check your connection and retry.")
    case .http(let code):return zh ? "服务请求失败（\(code)），请检查密钥、余额或网络。" : "API request failed (\(code)). Check your key, balance and connection."
    case .invalidResponse:return zh ? "回复中断或格式无效，请重试。" : "Incomplete or invalid response. Please retry."
    case .truncated:return zh ? "回复超过本轮限制，未执行不完整的操作。" : "Response exceeded this turn's limit. Incomplete actions were not executed."
    case .contextLimit:return zh ? "研究上下文超过容量，任务记录已保留。" : "Research context exceeds capacity. Task history was preserved."
    case .canvas:return zh ? "画布尚未就绪。" : "Canvas is not ready."
    }
  }
}

// Match the radial progress indicator without a time-dependent animation in
// deterministic store captures. Normal Agent requests retain ProgressView.
struct FrozenAgentProgress: View {
  var body: some View {
    ZStack {
      ForEach(0..<8) { index in
        Capsule().fill(Color.secondary.opacity(Double(index + 1) / 8))
          .frame(width:2.5,height:6).offset(y:-6)
          .rotationEffect(.degrees(Double(index)*45))
      }
    }.frame(width:20,height:20)
  }
}

struct AgentPanel: View {
  @ObservedObject var agent:LifeAgent
  var onCollapse: () -> Void = {}
  @State private var input=""
  @State private var settings=false
  @State private var confirmKeyDeletion=false
  @State private var keyInput=""
  @FocusState private var focused:Bool
  var body:some View {
    VStack(spacing:12) {
      if agent.busy {
        TimelineView(.periodic(from:.now,by:1)) { context in
          HStack(spacing:8) {
            if agent.storeSceneEnabled {
              FrozenAgentProgress()
            } else {
              ProgressView()
            }
            VStack(alignment:.leading,spacing:3) {
              Text(agent.progress).font(.footnote)
              let start=agent.activities.last?.started ?? agent.startedAt
              Text(agent.text("当前步骤已运行 ","Current step: ")+"\(agent.storeSceneEnabled ? agent.storeElapsedSeconds : Int(context.date.timeIntervalSince(start)))s")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
          }.padding(.horizontal,16).padding(.vertical,10).background(.ultraThinMaterial,in:Capsule())
        }.accessibilityLabel(agent.progress)
      }
      VStack(spacing:0) {
        HStack {
          Button { keyInput="";settings=true } label:{Image(systemName:"gearshape")}
            .accessibilityLabel(agent.text("API 密钥设置","API key settings"))
          Menu {
            ForEach(AgentProvider.allCases) { provider in
              Button(provider.title) { agent.selectProvider(provider); if !agent.keyReady { keyInput="";settings=true } }
            }
          } label: { Label(agent.provider.title,systemImage:"chevron.down") }
          if !agent.providerRestricted { Menu {
            ForEach(agent.models,id:\.self) { model in Button(model) { agent.selectModel(model) } }
            Button(agent.text("刷新模型","Refresh models")) { agent.refreshModels() }
          } label: { Label(agent.model.isEmpty ? agent.text("选择模型","Select model") : agent.model,systemImage:"chevron.down").lineLimit(1) }
          .disabled(!agent.keyReady || agent.busy) }
          Spacer(minLength:0)
          Button { focused=false; onCollapse() } label: {
            Image(systemName:"chevron.down").frame(width:44,height:44).contentShape(Rectangle())
          }
          .accessibilityLabel(agent.text("收起聊天窗口", "Collapse chat"))
        }.padding()
        Text(agent.text("内容由 AI 生成，请核实。", "AI-generated content. Please verify."))
          .font(.caption).foregroundStyle(.secondary)
          .frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal).padding(.bottom,8)
        if agent.providerRestricted {
          VStack(spacing:16) {
            Image(systemName:"globe").font(.title)
            Text(agent.regionMessage).multilineTextAlignment(.center)
            Button(agent.text("使用 DeepSeek", "Use DeepSeek")) { agent.selectProvider(.deepseek) }
            if agent.openAIRegion != .checking {
              Button(agent.text("重新检查", "Check again")) { agent.recheckRegion() }
            }
          }.frame(maxWidth:.infinity,maxHeight:.infinity).padding()
            .accessibilityIdentifier("agent-region-unavailable")
        } else if !agent.keyReady && !agent.storeSceneEnabled {
          VStack(spacing:12) {
            Image(systemName:"lock.fill").font(.title2)
            Text(agent.text("请先提供 ","Add your ")+agent.provider.title+agent.text(" API Key 以使用助手。"," API key to use the assistant."))
            Button(agent.text("设置 API Key","Set API key")) { keyInput="";settings=true }
          }.frame(maxWidth:.infinity,maxHeight:.infinity).padding()
        } else {
        ScrollViewReader { reader in
          ScrollView {
            LazyVStack(alignment:.leading,spacing:16) {
              if agent.messages.isEmpty { Text(agent.text("试试：放置一艘滑翔机，运行四代，看看它移动到了哪里。","Try placing a glider, advancing four generations, and checking where it moved.")).foregroundStyle(.secondary) }
              ForEach(agent.messages) { message in
                VStack(alignment:message.role == "user" ? .trailing : .leading,spacing:4) {
                  Text(message.role=="user" ? agent.text("我","Me") : "Life Agent (AI)").font(.caption).foregroundStyle(.secondary)
                  Text(message.text).textSelection(.enabled)
                    .padding(message.role == "user" ? 12 : 0)
                    .background(message.role == "user" ? Color.accentColor.opacity(0.18) : Color.clear,
                                in:RoundedRectangle(cornerRadius:16))
                }.frame(maxWidth:.infinity,alignment:message.role == "user" ? .trailing : .leading).id(message.id)
              }
              if !agent.liveResponse.isEmpty {
                Text(agent.liveResponse).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
              }
              Color.clear.frame(height:1).id("agent-current")
            }.padding()
          }.scrollDismissesKeyboard(.interactively)
            .onAppear { DispatchQueue.main.async { reader.scrollTo("agent-current",anchor:.bottom) } }
            .onChange(of:agent.messages.count) { _,_ in DispatchQueue.main.async { reader.scrollTo("agent-current",anchor:.bottom) } }
            .onChange(of:agent.liveResponse) { _,_ in DispatchQueue.main.async { reader.scrollTo("agent-current",anchor:.bottom) } }
        }
        }
        if !agent.configurationError.isEmpty { Text(agent.configurationError).font(.caption).foregroundStyle(.orange).padding(.horizontal) }
        if agent.keyReady && !agent.consent && !agent.storeSceneEnabled && !agent.providerRestricted {
          VStack(alignment:.leading,spacing:8) {
            Label(agent.text("发送前需要同意传输", "Consent required before sending"),systemImage:"hand.raised")
              .font(.subheadline.weight(.semibold))
            Text(agent.text("你尚未允许向 ", "You have not yet allowed ") + agent.provider.title +
                 agent.text(" 传输消息、必要的画布数据及工具结果，因此暂时无法发送消息。", " to receive your messages, necessary canvas data and tool results, so sending is currently unavailable."))
              .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Button(agent.text("同意传输给 ", "Allow transfer to ")+agent.provider.title) {
              agent.setConsent(true)
              if agent.available { focused=true }
            }.buttonStyle(.borderedProminent)
              .accessibilityIdentifier("agent-chat-consent")
            Text(agent.text("此授权按服务商保存在本机，可在设置中随时关闭。同意不会自动发送消息。", "Consent is saved on this device for this provider and can be revoked in settings. Agreeing does not send a message."))
              .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
          }.frame(maxWidth:.infinity,alignment:.leading).padding()
            .background(Color.accentColor.opacity(0.08))
        }
        if !agent.providerRestricted { Divider()
        HStack(alignment:.bottom) {
          TextField(agent.text("描述你想探索的结构…","Describe what you want to explore…"),text:$input,axis:.vertical)
            .lineLimit(1...4).focused($focused).submitLabel(.send).onSubmit { send() }
          if focused {
            Button { focused=false } label: { Image(systemName:"keyboard.chevron.compact.down") }
              .accessibilityLabel(agent.text("收起键盘", "Dismiss keyboard"))
          }
          if agent.busy {
            Button { agent.cancel() } label:{Image(systemName:"stop.circle.fill").font(.title2)}
              .accessibilityLabel(agent.text("停止","Stop"))
          } else {
            Button(action:send) { Image(systemName:"arrow.up.circle.fill").font(.title2) }
              .disabled(input.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || !agent.available || !agent.consent)
              .accessibilityLabel(agent.text("发送","Send"))
          }
        }.padding().disabled(!agent.keyReady) }
      }.background(.regularMaterial,in:RoundedRectangle(cornerRadius:24))
    }.padding(12)
      .onAppear {
        if agent.storeSceneEnabled { focused=false;settings=false }
        else if agent.providerRestricted { focused=false;settings=false }
        else if !agent.available { settings=true } else if agent.consent {
          #if targetEnvironment(simulator)
          focused=ProcessInfo.processInfo.environment["GOL_STORE_SCENE"] == nil
          #else
          focused=true
          #endif
        }
      }
      .onDisappear { focused=false }
      .onReceive(NotificationCenter.default.publisher(for:UIApplication.didBecomeActiveNotification)) { _ in
        agent.recheckRegion()
      }
      .onChange(of:agent.providerRestricted) { _,restricted in if restricted { focused=false } }
      .onChange(of:settings) { _,shown in if shown { focused=false } }
      .sheet(isPresented:$settings, onDismiss: {
        if agent.available && agent.consent && !agent.storeSceneEnabled { focused=true }
      }) {
        NavigationStack {
          Form {
            if agent.providerRestricted {
              Section(agent.provider.title) {
                Text(agent.regionMessage)
                Button(agent.text("使用 DeepSeek", "Use DeepSeek")) { agent.selectProvider(.deepseek) }
              }
            } else {
            Section(agent.provider.title) {
              SecureField(agent.keyReady ? agent.text("输入新密钥以替换","Enter a replacement key") : "API Key",text:$keyInput)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
              Link(agent.text("获取 API Key","Get an API key"),destination:agent.provider.keyURL)
              Button(agent.text("保存密钥","Save key")) {
                if agent.saveKey(keyInput) { keyInput="" }
              }.disabled(keyInput.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
              if agent.keyReady { Button(agent.text("删除密钥","Delete key"),role:.destructive) { confirmKeyDeletion=true } }
            }
            Toggle(agent.text("允许将消息及必要的画布数据发送给 ","Allow messages and necessary canvas data to be sent to ")+agent.provider.title,isOn:Binding(get:{agent.consent},set:{agent.setConsent($0)}))
            Text(agent.text("此选择会保存在本机，按服务商分别记录；你可以随时关闭授权。", "This choice is saved on this device separately for each provider. You can turn it off at any time.")).font(.footnote)
            Text(agent.text("密钥仅保存在此设备的安全存储中，不内置应用密钥。仅使用助手时向所选服务商发送请求，费用由你的 API 账户承担。","Your key stays in this device’s secure storage. Requests go to the selected provider only when using the assistant and are billed to your API account.")).font(.footnote)
            if !agent.configurationError.isEmpty { Text(agent.configurationError).foregroundStyle(.orange) }
            }
            Section(agent.text("应用投诉与反馈", "App complaints and feedback")) {
              Link(agent.text("联系开发者", "Contact the developer"), destination:URL(string:"mailto:support@lazyjazz.net")!)
              Text("support@lazyjazz.net").font(.footnote).textSelection(.enabled)
              Text(agent.text("受理应用功能、隐私及 AI 使用中的投诉举报，核查应用侧问题；模型内容或 API 服务问题可同时联系服务商。请说明问题、发生时间和应用版本，可自愿提供脱敏截图。请勿发送 API Key 或其他敏感信息；不会自动附带对话或存档。", "Report app, privacy or AI-related concerns to the developer for review of app-side issues. You may also contact the provider about model content or API services. Describe the issue, when it occurred and your app version; redacted screenshots are optional. Do not send API keys or other sensitive information. Conversations and saves are not attached automatically.")).font(.footnote)
            }
            if agent.provider == .deepseek {
              Section(agent.text("DeepSeek 内容投诉与反馈", "DeepSeek content complaints and feedback")) {
                Link(agent.text("邮件投诉与反馈", "Report by email"), destination:URL(string:"mailto:api-service@deepseek.com")!)
                Text("api-service@deepseek.com").font(.footnote).textSelection(.enabled)
                Link(agent.text("开放平台 · 联系我们", "Open platform · Contact us"), destination:URL(string:"https://platform.deepseek.com/")!)
                Text(agent.text("登录开放平台后选择“联系我们”。模型生成内容及 API 服务问题请联系 DeepSeek；应用界面、存储和工具执行问题由本应用开发者处理。不会自动发送密钥或会话内容。", "Sign in to the open platform and choose Contact us. Contact DeepSeek about model output and API services; the app developer handles interface, storage and tool execution issues. No keys or conversation content are sent automatically.")).font(.footnote)
              }
            }
          }.navigationTitle(agent.text("助手设置","Agent settings"))
            .toolbar { Button(agent.text("完成","Done")) { settings=false } }
        }.presentationDetents([.medium, .large])
          .alert(agent.text("删除 API Key？", "Delete API key?"), isPresented:$confirmKeyDeletion) {
            Button(agent.text("取消", "Cancel"), role:.cancel) {}
            Button(agent.text("删除", "Delete"), role:.destructive) { agent.deleteKey(); keyInput="" }
          } message: {
            Text(agent.text("将从此设备移除 ", "Remove the ")+agent.provider.title+agent.text(" 的密钥。再次使用时需要重新填写，不会注销服务商账户。", " key from this device. You will need to enter it again to use this provider. Your provider account is unaffected."))
          }
      }
  }
  private func send() {
    let value=input.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !agent.busy, !value.isEmpty else { return }
    guard agent.available else { focused=false;settings=true;return }
    guard agent.consent else { focused=false;return }
    input="";focused=false;agent.send(value)
  }
}

struct AgentLauncher:View {
  let title:String
  let action:()->Void
  var body:some View {
    Button(action:action) {
      HStack {Image(systemName:"sparkles");Text(title).foregroundStyle(.secondary);Spacer();Image(systemName:"bubble.left.and.text.bubble.right")}
        .padding(.horizontal,18).frame(height:48)
    }.buttonStyle(.plain).modifier(AgentGlass())
  }
}
struct AgentGlass:ViewModifier {
  func body(content:Content)->some View {
    if #available(iOS 26.0,*) { content.glassEffect(.regular.interactive(),in:.capsule) }
    else { content.background(.ultraThinMaterial,in:Capsule()) }
  }
}
