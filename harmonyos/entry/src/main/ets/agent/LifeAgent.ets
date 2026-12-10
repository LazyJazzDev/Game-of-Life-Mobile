import { isAgentNetworkError, agentConnectionMessage, agentServiceErrorMessage } from './AgentNetwork';
import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';

export interface TemplatePart { name: string; x: number; y: number; rotation?: number; mirror?: number; columns?: number; rows?: number; dx?: number; dy?: number; }
export interface AgentArgs {
  work_brief?: string;
  summary?: string; evidence?: string[]; question?: string; reason?: string;
  url?: string; document?: string; offset?: number; length?: number; content?: string; code?: string; language?: string;
  template_name?: string;
  rle?: string; parts?: TemplatePart[]; mode?: string;
  action?: string; value?: number; x?: number; y?: number;
  width?: number; height?: number; cells?: number[][]; query?: string; name?: string;
}
interface ToolFunction { name: string; arguments: string; }
interface ToolCall { id: string; type: string; function: ToolFunction; }
interface Message {
  role: string; content: string; reasoning_content?: string;
  tool_calls?: ToolCall[]; tool_call_id?: string;
}
interface DeltaFunction { name?: string; arguments?: string; }
interface DeltaCall { index: number; id?: string; function?: DeltaFunction; }
interface Delta { content?: string; reasoning_content?: string; tool_calls?: DeltaCall[]; }
interface Choice { delta?: Delta; finish_reason?: string; }
interface Completion { choices: Choice[]; }
interface RequestBody {
  model: string; messages: Message[]; tools: Object[];
  thinking?: Thinking; reasoning_effort?: string; max_tokens?: number; max_completion_tokens?: number; stream: boolean;
}
interface ResponseInput { type?: string; role?: string; content?: string; call_id?: string; output?: string; name?: string; arguments?: string; }
interface ResponseTool { type: string; name: string; description?: string; parameters: Object; strict: boolean; }
interface ChatTool { function: ToolDefinition; }
interface ToolDefinition { name: string; description?: string; parameters: Object; }
interface ResponseReasoning { effort: string; }
interface ResponseRequest { model: string; input: ResponseInput[]; tools: ResponseTool[]; stream: boolean; store: boolean; max_output_tokens: number; reasoning?: ResponseReasoning; }
interface ResponseItem { type: string; call_id?: string; name?: string; arguments?: string; }
interface ResponseValue { status: string; output: ResponseItem[]; }
interface ResponseEvent { type: string; delta?: string; response?: ResponseValue; }
interface Thinking { type: string; }
export interface AgentTrace { name: string; arguments: string; result: string; }
export interface AgentLine { role: string; text: string; }

export interface AgentActivity { title: string; detail: string; started: number; finished: boolean; failed: boolean; }
export class LifeAgent {
  private hasModelFeedback: boolean = false;
  private layoutNeedsSave: boolean = false;
  private savedLayoutFingerprints: Set<string> = new Set<string>();
  key: string = '';
  model: string = '';
  provider: string = 'deepseek';
  baseURL: string = 'https://api.deepseek.com';
  systemPrompt: string = '';
  liveResponse: string = '';
  activities: AgentActivity[] = [];
  cancelResearch: () => void = () => {};
  private ticker: number = -1;
  private updated: number = 0;
  private endStream?: () => void;
  busy: boolean = false;
  consent: boolean = false;
  lines: AgentLine[] = [];
  trace: AgentTrace[] = [];
  progress: string = '';
  changed: () => void = () => {};
  execute: (name: string, args: AgentArgs) => Promise<string> = async () => '{"ok":false}';
  tools: Object[] = [];
  private history: Message[] = [];
  private request?: http.HttpRequest;
  private epoch: number = 0;
  zh: boolean = true;
  text(zh: string, en: string): string { return this.zh ? zh : en; }
  private recoverHistory(): void {
    let index = 0;
    while (index < this.history.length) {
      const calls = this.history[index].tool_calls;
      if (!calls?.length) { index++; continue; }
      const pending = new Set<string>(calls.map((call: ToolCall) => call.id));
      let next = index + 1;
      while (next < this.history.length && this.history[next].role === 'tool') {
        const id = this.history[next].tool_call_id;
        if (id) pending.delete(id);
        next++;
      }
      if (pending.size) {
        this.history = this.history.slice(0, index);
        this.history.push({role: 'user', content: this.text("上一次运行在一批工具执行期间中断。原始请求和此前完成的工作仍保留在会话中。部分被中断的操作可能已经生效；重复编辑前先检查当前状态。已保留的研究文档仍然可用。",'The previous run was interrupted during a tool batch. The original request and earlier completed work remain in this conversation. Some interrupted actions may already have taken effect; inspect current state before repeating any edits. Retained research documents remain available.')});
        return;
      }
      index = next;
    }
  }
  resetConversation(): void {
    this.cancel(); this.history = []; this.lines = []; this.activities = [];
    this.progress = ''; this.liveResponse = ''; this.changed();
  }
  cancel(): void {
    const wasBusy = this.busy;
    this.epoch++; this.endStream?.(); this.endStream = undefined; this.cancelResearch();
    if (this.liveResponse.trim()) this.lines.push({role: 'assistant', text: this.liveResponse});
    clearInterval(this.ticker); this.liveResponse = '';
    this.request?.destroy(); this.request = undefined;
    this.busy = false; this.recoverHistory();
    if (wasBusy) this.progress = this.text('已停止', 'Stopped'); this.changed();
  }
  private updateBrief(value: string): void {
    const sentence = value.trim().split(/[。！？!?\n]/)[0].trim();
    if (sentence) { this.hasModelFeedback = true; this.progress = sentence.slice(0, 160); }
  }
  private reportBrief(value: string): void {
    const brief = value.trim();
    this.updateBrief(brief);
    const last = this.lines[this.lines.length-1];
    if (!last || last.role !== 'assistant' || last.text.trim() !== brief) this.lines.push({role: 'assistant', text: brief});
    this.changed();
  }
  private toolProgress(name: string, args: AgentArgs): string {
    if (name === 'research_fetch') return this.text('正在读取公开资料…', 'Reading public sources…');
    if (name === 'research_read') return this.text('正在阅读研究文档…', 'Reading research documents…');
    if (name === 'research_write') return this.text('正在保存研究程序…', 'Saving research program…');
    if (name === 'research_script') return (args.code ?? '').includes('life_evolve') || (args.code ?? '').includes('life.evolve') ? this.text('正在演化并验证结构…', 'Evolving and verifying the structure…') : this.text('正在运行研究程序…', 'Running a research program…');
    if (name === 'template_save' || name === 'template_compose') return this.text('正在保存和组合图样模板…', 'Saving and composing templates…');
    if (name === 'template_place') return this.text('正在批量放置完整模板…', 'Placing the complete template…');
    if (name === 'canvas_summary') return this.text('正在核验画布结构…', 'Verifying canvas structure…');
    if (name === 'canvas_fit') return this.text('正在适配结构视野…', 'Fitting the structure…');
    if (name === 'pattern_search') return this.text('正在查找已知结构…', 'Finding known structures…');
    if (name === 'pattern_place') return this.text('正在放置结构：', 'Placing pattern: ') + (args.name ?? '');
    if (name === 'canvas_state') return this.text('正在检查画布状态…', 'Checking canvas state…');
    if (name === 'canvas_read') return this.text('正在读取区域细胞…', 'Reading cells in the region…');
    if (name === 'canvas_edit') return this.text('正在修改细胞布局…', 'Editing cell layout…');
    if (name === 'canvas_control') {
      if (args.action === 'step') return this.text(`正在推进 ${args.value} 代…`, `Advancing ${args.value} generations…`);
      if (args.action === 'view') return this.text('正在调整视野…', 'Adjusting the view…');
      if (args.action === 'speed') return this.text('正在调整演化速度…', 'Changing simulation speed…');
      if (args.action === 'reset' || args.action === 'randomize') return this.text('等待你确认画布操作…', 'Waiting for your confirmation…');
      if (args.action === 'play') return args.value ? this.text('正在开始模拟…', 'Starting simulation…') : this.text('正在暂停模拟…', 'Pausing simulation…');
    }
    return this.text('正在查询研究资料…', 'Looking up research sources…');
  }
  private activity(title: string): void {
    this.activities.push({ title: title, detail: '', started: Date.now(), finished: false, failed: false });
    if (this.activities.length > 12) this.activities.shift();
    this.changed();
  }
  private finishActivity(error: string = ''): void {
    const item = this.activities[this.activities.length-1];
    if (item) { item.finished = true; item.failed = error.length > 0; if (error) item.detail = error.slice(0, 240); }
    this.changed();
  }
  private responsesBody(effort: string): ResponseRequest {
    const input: ResponseInput[] = [];
    for (const message of this.history) {
      if (message.role === 'tool') input.push({type:'function_call_output',call_id:message.tool_call_id,output:message.content});
      else {
        if (message.content) input.push({role:message.role,content:message.content});
        for (const call of message.tool_calls ?? []) input.push({type:'function_call',call_id:call.id,name:call.function.name,arguments:call.function.arguments});
      }
    }
    const functions = (this.tools as ChatTool[]).map((tool: ChatTool): ResponseTool => {
      return {type:'function',name:tool.function.name,description:tool.function.description,parameters:tool.function.parameters,strict:false};
    });
    const body: ResponseRequest = {model:this.model,input:input,tools:functions,stream:true,store:false,max_output_tokens:this.model.startsWith('gpt-4') ? 8192 : 32768};
    if (this.model.startsWith('gpt-5') || this.model.startsWith('gpt-6') || this.model.startsWith('o3') || this.model.startsWith('o4')) body.reasoning = {effort:effort};
    return body;
  }
  private async completion(effort: string, epoch: number): Promise<Message> {
    if (JSON.stringify(this.history).length > 384*1024) {
      for (let i = 1; i < this.history.length-8; i++) {
        const m = this.history[i];
        if (m.role === 'tool' && m.content.length > 1800)
          m.content = m.content.slice(0,1400) + '\n[Older output abbreviated; use research_read/script to inspect retained workspace documents.]';
      }
    }
    if (JSON.stringify(this.history).length > 2*1024*1024) throw new Error('context_limit');
    const request = http.createHttp(); this.request = request;
    const body: RequestBody = { model: this.model, messages: this.history, tools: this.tools, stream: true };
    if (this.provider === 'deepseek') {
      body.thinking = { type: 'enabled' }; body.reasoning_effort = effort; body.max_tokens = 32768;
    } else {
      body.max_completion_tokens = this.model.startsWith('gpt-4') ? 8192 : 32768;
      if (this.model.startsWith('gpt-5') || this.model.startsWith('o3') || this.model.startsWith('o4')) body.reasoning_effort = effort;
    }
    const decoder = new util.TextDecoder('utf-8');
    let buffer = '', content = '', reasoning = '', failure = '';
    let done = false;
    let connected = false, accepted = false;
    const started = Date.now();
    const waiting = (value: string): void => {
      if (epoch !== this.epoch || content.length || this.hasModelFeedback) return;
      this.progress = value;
      this.changed();
    };
    waiting(this.text('正在连接 Agent 服务…', 'Connecting to the Agent service…'));
    request.on('headersReceive', () => {
      connected = true;
      waiting(this.text('已连接，等待服务端接收任务…', 'Connected; waiting for the server to accept the task…'));
    });
    const calls: ToolCall[] = [];
    const ended = new Promise<void>((resolve: () => void) => {
      this.endStream = resolve;
      request.on('dataEnd', () => resolve());
    });
    request.on('dataReceive', (bytes: ArrayBuffer) => {
      if (epoch !== this.epoch || failure.length > 0) return;
      buffer += decoder.decodeToString(new Uint8Array(bytes), { stream: true });
      let end = buffer.indexOf('\n');
      while (end >= 0) {
        const line = buffer.slice(0, end).trim(); buffer = buffer.slice(end+1);
        end = buffer.indexOf('\n');
        if (!line.startsWith('data:')) continue;
        const raw = line.slice(5).trim();
        if (raw === '[DONE]') { done = true; continue; }
        try {
          if (this.provider === 'openai') {
            const event = JSON.parse(raw) as ResponseEvent;
            accepted = true;
            if (event.type === 'response.output_text.delta') {
              content += event.delta ?? ''; this.liveResponse = content; this.updateBrief(content);
              this.changed();
            }
            if (event.type === 'response.incomplete') failure = 'response_truncated';
            if (event.type === 'response.failed' || event.type === 'error') failure = 'invalid_stream';
            if (event.type === 'response.completed') {
              if (event.response?.status !== 'completed') { failure = 'invalid_stream'; continue; }
              for (const item of event.response.output) {
                if (item.type !== 'function_call') continue;
                if (!item.call_id || !item.name || !item.arguments) { failure = 'invalid_tool_call'; break; }
                calls.push({id:item.call_id,type:'function',function:{name:item.name,arguments:item.arguments}});
              }
              done = true;
            }
            if (content.length > 256*1024) failure = 'response_truncated';
            continue;
          }
          const choice = (JSON.parse(raw) as Completion).choices?.[0];
          const delta = choice?.delta;
          if (choice && !accepted) {
            connected = true; accepted = true;
            waiting(this.text('服务端已接收，正在等待推理结果…', 'Server accepted the request; waiting for reasoning…'));
          }
          if (choice?.finish_reason === 'length') { failure = 'response_truncated'; continue; }
          if (!delta) continue;
          if (delta.reasoning_content) { reasoning += delta.reasoning_content; }
          if (delta.content) { content += delta.content; this.liveResponse = content; this.updateBrief(content); }
          for (const change of delta.tool_calls ?? []) {
            if (!calls[change.index]) calls[change.index] = { id: '', type: 'function', function: {name: '', arguments: ''} };
            const call = calls[change.index];
            if (change.id) call.id = change.id;
            call.function.name += change.function?.name ?? '';
            call.function.arguments += change.function?.arguments ?? '';
            if (call.function.name === 'research_script' || call.function.name === 'research_write') {
              const item = this.activities[this.activities.length-1];
              if (item) { item.detail = `${Math.floor(call.function.arguments.length/1024)} KB`; }
            }
          }
          if (content.length + reasoning.length > 256*1024) failure = 'response_truncated';
          if (Date.now()-this.updated > 100) { this.updated = Date.now(); this.changed(); }
        } catch (_) { failure = 'invalid_stream'; }
      }
    });
    try {
      const status = await request.requestInStream(this.baseURL + (this.provider === 'openai' ? '/responses' : '/chat/completions'), {
        method: http.RequestMethod.POST, header: { 'Content-Type': 'application/json', 'Authorization': `Bearer ${this.key.trim()}` },
        extraData: this.provider === 'openai' ? JSON.stringify(this.responsesBody(effort)) : JSON.stringify(body), connectTimeout: 30000, readTimeout: 0
      });
      connected = true;
      if (status !== 200) throw new Error(`HTTP ${status}`);
      await ended;
      if (failure) throw new Error(failure);
      if (!done) throw new Error('incomplete_stream');
      if (calls.some((call: ToolCall) => !call.id || !call.function.name || !call.function.arguments)) throw new Error('invalid_tool_call');
      const message: Message = { role: 'assistant', content: content };
      if (this.provider === 'deepseek') message.reasoning_content = reasoning;
      if (calls.length) message.tool_calls = calls;
      return message;
    } catch (error) {
      const message = (error as Error).message;
      const code = (error as TransportError).code ?? 0;
      console.info(`Agent transport: connected=${connected}, accepted=${accepted}, elapsedMs=${Date.now()-started}, code=${code}`);
      if (epoch !== this.epoch) throw error as Error;
      if (isAgentNetworkError(error as Error)) {
        if (!connected) {
          const diagnostic = await agentConnectionMessage(this.provider, this.zh);
          if (epoch !== this.epoch) throw error as Error;
          throw new Error(diagnostic);
        }
        throw new Error(accepted ? this.text('与 Agent 的连接已中断，任务记录已保留；这不表示推理失败，请重试继续。', 'The Agent connection was interrupted. Task history is retained; reasoning has not been marked as failed. Retry to continue.') :
          connected ? this.text('已连接服务，但尚未收到任务接收确认，连接随后中断。请重试。', 'Connected, but the connection ended before task acceptance was confirmed. Please retry.') :
          this.text('未能连接 Agent 服务，请检查网络后重试。', 'Could not connect to the Agent service. Check your connection and retry.'));
      }
      throw error as Error;
    } finally { this.endStream = undefined; request.destroy(); if (this.request === request) this.request = undefined; }
  }
  async send(input: string): Promise<void> {
    if (this.busy || !this.model || !this.key.trim() || !this.consent || !input.trim() || !this.systemPrompt) return;
    this.recoverHistory();
    this.savedLayoutFingerprints.clear();
    this.hasModelFeedback = false;
    this.lines.push({role: 'user', text: input.trim()});
    this.progress = this.text('已收到你的任务，正在连接 Agent…', 'Task received. Connecting to the Agent…');
    this.lines.push({role: 'assistant', text: this.progress});
    this.busy = true; const epoch = ++this.epoch; this.changed();
    if (!this.history.length) this.history.push({role: 'system', content: this.systemPrompt});
    this.history.push({role: 'user', content: input.trim()});
    this.ticker = setInterval(() => this.changed(), 1000);
    let failed = false, waiting = false, effort = 'high';
    try {
      while (true) {
        if (epoch !== this.epoch) return;
        this.activity(this.text('模型回复', 'Model response'));
        let message: Message;
        try { message = await this.completion(effort, epoch); effort = 'high'; }
        catch (error) {
          if ((error as Error).message !== 'response_truncated') throw error as Error;
          effort = 'low'; this.liveResponse = '';
          this.finishActivity(this.text('回复过长，拆分后继续', 'Response too long; continuing with smaller steps'));
          this.history.push({role: 'user', content: this.text("上一条回复超过输出限制，未执行任何不完整的工具调用。继续原始任务，用 research_write 将代码拆为小型可复用模块；不要在每次调用中重复整个长程序。现在推进一个具体的小步骤。",'The previous response exceeded the output limit and no incomplete tool call was executed. Continue the original task. Break code into small reusable modules using research_write. Emit one small concrete step now.')});
          continue;
        }
        if (epoch !== this.epoch) return;
        this.finishActivity(); this.history.push(message); this.liveResponse = '';
        if (message.content) { this.lines.push({role: 'assistant', text: message.content}); this.updateBrief(message.content); }
        this.changed();
        if (!message.tool_calls?.length) {
          this.history.push({role: 'user', content: this.text("对照实际成功的工具结果检查原始请求。如果仍有未实现或未验证的内容，立即继续下一步具体工作。选择实现方法、开展常规研究或分步推进已获授权，不要询问是否继续或是否接受缩减范围。一次检索失败或有限的碰撞扫描不能证明不可能。声称资料不存在前，通过 research_find 搜索完整的保留文档和仓库索引。只有所有要求都满足时才能调用 task_complete；仅在确实缺少用户特有信息或需要破坏性操作确认时调用 task_wait。","Audit the original request against your actual successful tool results. If anything remains unimplemented or unverified, continue with the next concrete step now. Choosing an engineering approach or proceeding through smaller milestones is already authorized; do not ask me to approve ordinary research or a reduced scope. A failed search or a small collision scan does not establish impossibility. Search complete retained documents and repository indexes with research_find before claiming resources are absent. Call task_complete only when all requirements are met, or task_wait only for genuinely missing user-specific information or destructive confirmation.")});
          continue;
        }
        for (const call of message.tool_calls) {
          if (epoch !== this.epoch) return;
          let value: string;
          let finished = false;
          try {
            const args = JSON.parse(call.function.arguments) as AgentArgs;
            if (args.work_brief?.trim()) this.reportBrief(args.work_brief);
            this.activity(this.toolProgress(call.function.name, args));
            if (call.function.name === 'task_complete') {
              if (this.layoutNeedsSave && this.savedLayoutFingerprints.size) {
                const current = JSON.parse(await this.execute('canvas_fingerprint', {})) as ToolResult;
                if (current.ok && current.layout_fingerprint && this.savedLayoutFingerprints.has(current.layout_fingerprint)) this.layoutNeedsSave = false;
              }
              const evidence: string[] = Array.isArray(args.evidence) ? args.evidence : typeof args.evidence === 'string' ? [args.evidence] : [];
              if (!args.summary?.trim() || !evidence.length || evidence.some(item => typeof item !== 'string' || !item.trim())) {
                value = '{"ok":false,"error":"invalid_completion","next_action":"Provide summary as a nonempty string and evidence as a nonempty array of nonempty strings, each citing a successful tool result for a requirement."}';
              } else if (this.layoutNeedsSave) {
                value = '{"ok":false,"error":"layout_save_required","next_action":"Choose a layout name and call canvas_save. If name_exists, rename and retry. Then call task_complete."}';
              } else {
                this.lines.push({role: 'assistant', text: args.summary}); this.updateBrief(args.summary); finished = true;
                value = '{"ok":true,"completed":true}';
              }
            } else if (call.function.name === 'task_wait') {
              if (!args.question?.trim() || !['missing_user_information', 'destructive_confirmation'].includes(args.reason ?? '')) throw new Error('invalid_wait');
              this.lines.push({role: 'assistant', text: args.question}); finished = true; waiting = true;
              value = '{"ok":true,"waiting_for_user":true}';
            } else value = await this.execute(call.function.name, args);
          } catch (error) { value = JSON.stringify({ok: false, error: (error as Error).message}); }
          if (epoch !== this.epoch) return;
          this.trace.push({name: call.function.name, arguments: call.function.arguments, result: value});
          this.history.push({role: 'tool', tool_call_id: call.id, content: value});
          const result = JSON.parse(value) as ToolResult;
          if (result.ok === true) {
            const args = JSON.parse(call.function.arguments) as AgentArgs;
            if (['canvas_edit', 'template_place'].includes(call.function.name)) this.layoutNeedsSave = true;
            if (call.function.name === 'canvas_save') {
              this.layoutNeedsSave = false;
              if (result.layout_fingerprint) this.savedLayoutFingerprints.add(result.layout_fingerprint);
            }
            if (call.function.name === 'canvas_control' && ['reset', 'randomize'].includes(args.action ?? '')) this.layoutNeedsSave = false;
          }
          this.finishActivity(result.ok === false ? (result.error ?? 'tool_failed') : '');
          if (finished) return;
        }
      }
    } catch (error) {
      failed = true;
      if (epoch === this.epoch) this.lines.push({role: 'assistant', text: this.text('请求未完成：', 'Request failed: ') + agentServiceErrorMessage((error as Error).message, this.zh)});
    } finally {
      if (epoch === this.epoch) {
        clearInterval(this.ticker); this.request?.destroy(); this.request = undefined;
        this.busy = false; this.liveResponse = ''; this.progress = failed ? this.text('请求失败', 'Request failed') : waiting ? this.text('等待你的信息', 'Waiting for your input') : this.hasModelFeedback ? this.progress : this.text('已完成', 'Finished'); this.changed();
      }
    }
  }
}
interface ToolResult { ok?: boolean; error?: string; layout_fingerprint?: string; }

interface TransportError { code?: number; }
