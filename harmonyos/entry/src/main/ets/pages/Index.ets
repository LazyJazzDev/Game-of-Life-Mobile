import { AgentNetworkState, agentServiceErrorMessage } from '../agent/AgentNetwork';
import { preferences } from '@kit.ArkData';
import { AGENT_PROVIDERS, AgentKeyStore, agentModels } from '../agent/AgentProvider';
import { AgentResearch, ResearchResult, ResearchValue } from '../agent/AgentResearch';
import { util } from '@kit.ArkTS';
import { LifeAgent, AgentArgs, AgentLine, AgentActivity } from '../agent/LifeAgent';
import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { sensor } from '@kit.SensorServiceKit';
import settings from '@ohos.settings';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import native from 'libgameoflife.so';
import { deviceInfo } from '@kit.BasicServicesKit';
import { HostedPrivacy } from '../privacy/HostedPrivacy';

interface AgentDiagnosticConfig { provider: string; key: string; model: string; }
interface StoreAgentText { provider: string; model: string; prompt: string; reply: string; progress: string; }
interface StoreAgentScene { id: string; elapsedSeconds: number; rle: string; zh: StoreAgentText; en: StoreAgentText; }
interface NativeTemplateResult { ok: boolean; error?: string; }
interface PatternFile { name: string; modified: number; }
// A named pattern from the built-in Life Lexicon library (game/patterns/library.json).
interface AgentPatternMatch { name: string; category: string; width: number; height: number; }
interface BuiltinPattern {
  name: string; category: string; width: number; height: number; period?: number; speed?: string; rle: string;
}
interface PatternDocument { patterns: BuiltinPattern[]; }
// One row of the library list: a section header, a saved pattern or a built-in one.
interface LibraryRow {
  key: string; header?: string; folder?: string; title?: string; count?: number;
  saved?: PatternFile; builtin?: BuiltinPattern;
}

const LEXICON_LICENSE: string = 'https://creativecommons.org/licenses/by-sa/3.0/';
const CATEGORY_ORDER: string[] = ['still', 'oscillator', 'spaceship', 'gun', 'puffer', 'methuselah', 'other'];

class LibraryRows implements IDataSource {
  private rows: LibraryRow[] = [];
  private listeners: DataChangeListener[] = [];
  set(rows: LibraryRow[]): void {
    this.rows = rows;
    this.listeners.forEach((listener: DataChangeListener) => listener.onDataReloaded());
  }
  totalCount(): number { return this.rows.length; }
  getData(index: number): LibraryRow { return this.rows[index]; }
  registerDataChangeListener(listener: DataChangeListener): void { this.listeners.push(listener); }
  unregisterDataChangeListener(listener: DataChangeListener): void {
    this.listeners = this.listeners.filter((item: DataChangeListener) => item !== listener);
  }
}

// Category names are the string resources category_<id>; speed directions are direction_<name>.
function patternDetail(pattern: BuiltinPattern, text: (name: string) => string): string {
  const parts: string[] = [];
  if (pattern.speed) {
    parts.push(pattern.speed.replace(/ (diagonal|orthogonal|oblique)$/,
      (match: string, direction: string): string => ` ${text(`direction_${direction}`)}`));
  }
  if (pattern.period && pattern.period > 1) parts.push(`p${pattern.period}`);
  parts.push(`${pattern.width}×${pattern.height}`);
  return parts.join(' · ');
}

// Life .cells text for a run-length encoded pattern.
function patternCells(pattern: BuiltinPattern): string {
  const rows: string[] = [];
  let row = '';
  let count = '';
  for (const c of pattern.rle) {
    if (c >= '0' && c <= '9') { count += c; continue; }
    const n = count.length > 0 ? Number(count) : 1;
    count = '';
    if (c === 'b') row += '.'.repeat(n);
    else if (c === 'o') row += 'O'.repeat(n);
    else if (c === '$' || c === '!') {
      rows.push(row);
      for (let i = 1; i < n && c === '$'; i++) rows.push('');
      row = '';
      if (c === '!') break;
    }
  }
  const lines = rows.map((line: string) => line.padEnd(pattern.width, '.'));
  return `!Name: ${pattern.name}\n!Life Lexicon (Stephen A. Silver et al.), adapted under CC BY-SA 3.0: https://creativecommons.org/licenses/by-sa/3.0/\n${lines.join('\n')}\n`;
}
interface NativeCommand {
  tablet?: boolean;
  diagnostic?: boolean;
  captureCellPixels?: number;
  frames?: number;
  payload?: string;
  type: string; value?: number | boolean; axis?: number; path?: string; angle?: number; kind?: number;
  x?: number; y?: number; right?: number; request?: number;
}
class NativeStatus {
  ready: boolean = false;
  error: string = '';
  fileError: string = '';
  device: string = '';
  resources: string = '';
  fps: number = 0;
  frames: number = 0;
  canvasX: number = 0; canvasY: number = 0; canvasWidth: number = 1; canvasHeight: number = 1; rulerInset: number = 0;
  fileRequest: number = 0;
  confirmationRequest: number = 0;
  confirmationRevision: number = 0;
  fileRevision: number = 0;
  agentId: number = 0;
  agentReply: string = "";
  sizeAxis: number = 0;
  sizeValue: number = 64;
}

// iOS dark-mode system colors, so both apps share one visual language.
const BACKGROUND = '#000000';
// Grouped rows on a sheet, one level above the sheet background.
const SHEET = '#1C1C1E';
const SHEET_ROW = '#2C2C2E';
const SEPARATOR = '#38383A';
const LABEL = '#FFFFFF';
const SECONDARY = '#99EBEBF5';
const HEADER = '#8D8D93';
const TINT = '#0A84FF';
const FILL = '#3D767680';
const DESTRUCTIVE = '#FF453A';
// A hidden gesture indicator reports no avoid area; keep its touch strip clear.
const HIDDEN_INDICATOR_VP = 16;

function pad(value: number): string {
  return value < 10 ? `0${value}` : `${value}`;
}

function patternDate(seconds: number): string {
  const d = new Date(seconds * 1000);
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

// A file name for the in-app pattern library, without directories or reserved characters.
function patternName(name: string): string {
  const base = name.trim().replace(/\.cells$/i, '').replace(/[\\/:*?"<>|]/g, '_').trim();
  return base.length > 0 ? base : '';
}

function rectEnd(start: number, size: number): number {
  return size > 0 ? start + size : 0;
}

class FileOperationError extends Error {
  resourceKey: string;
  constructor(resourceKey: string) {
    super(resourceKey);
    this.resourceKey = resourceKey;
  }
}

@Entry
@Component
struct Index {
  @StorageLink('agentForeground') @Watch('agentVisibilityChanged') private agentForeground: boolean = true;
  private agentSmokeStarted: boolean = false;
  @State private agentStoreScene: boolean = false;
  private storeSceneRle: string = '';
  private storeSceneStarted: boolean = false;
  @StorageLink('portraitLocked') @Watch('updateIconTracking') private portraitLocked: boolean = true;
  private gravityTracking: boolean = false;
  private gravityIconAngle: number = 0;
  private rotationSettingsObserved: boolean = false;
  private systemAutoRotation: boolean = false;
  private rotationSettingChanged = (): void => { this.updateIconTracking(); };
  private gravityChanged = (value: sensor.GravityResponse): void => {
    if (!this.gravityTracking || !this.portraitLocked || !this.agentForeground || !this.systemAutoRotation) return;
    // Ignore a nearly flat phone and keep its last useful icon direction.
    if (Math.hypot(value.x, value.y) < 4) return;
    const angle = Math.round(Math.atan2(value.x, value.y) / (Math.PI / 2)) * (Math.PI / 2);
    if (Math.abs(angle - this.gravityIconAngle) < 0.01) return;
    this.gravityIconAngle = angle;
    this.send({ type: 'icons', angle });
  };
  private updateIconTracking(): void {
    const active = this.pageAlive && this.opened && this.privacyAgreed && this.agentForeground && this.portraitLocked;
    const key = settings.general.ACCELEROMETER_ROTATION_STATUS;
    const domain = settings.domainName.DEVICE_SHARED;
    try {
      if (active) {
        if (!this.rotationSettingsObserved) {
          this.rotationSettingsObserved = settings.registerKeyObserver(this.context(), key, domain,
            this.rotationSettingChanged);
        }
        this.systemAutoRotation = settings.getValueSync(this.context(), key, '0', domain) === '1';
      } else {
        if (this.rotationSettingsObserved) {
          settings.unregisterKeyObserver(this.context(), key, domain);
          this.rotationSettingsObserved = false;
        }
        this.systemAutoRotation = false;
      }
    } catch (_) { this.systemAutoRotation = false; }
    const enabled = active && this.systemAutoRotation;
    if (!this.portraitLocked) {
      this.gravityIconAngle = 0;
      this.send({ type: 'icons', angle: 0 });
    }
    if (enabled === this.gravityTracking) return;
    try {
      if (enabled) sensor.on(sensor.SensorId.GRAVITY, this.gravityChanged, { interval: 200000000 });
      else sensor.off(sensor.SensorId.GRAVITY, this.gravityChanged);
      this.gravityTracking = enabled;
    } catch (_) { this.gravityTracking = false; }
  }
  private agentTraceCount: number = -1;
  private researchTestStarted: boolean = false;
  private agentKeyImported: boolean = false;
  private agent: LifeAgent = new LifeAgent();
  private research: AgentResearch = new AgentResearch();
  @State private agentLive: string = '';
  private agentPreviewPending: string = '';
  private agentPreviewTimer: number = -1;
  private agentNativeInFlight: number = 0;
  @State private agentOutcome: string = '';
  @State private agentActivities: AgentActivity[] = [];
  @State private agentElapsed: number = 0;
  @State private agentSettings: boolean = false;
  @State private agentVisible: boolean = false;
  @State private agentDockTop: boolean = false;
  @State private agentDragX: number = 0;
  @State private agentDragY: number = 0;
  @State private agentCanvasX: number = 0;
  @State private agentCanvasY: number = 0;
  @State private agentCanvasWidth: number = 1;
  @State private agentCanvasHeight: number = 1;
  @State private agentRulerInset: number = 0;
  @State private agentBusy: boolean = false;
  @State private agentProgress: string = '';
  @State private agentInput: string = '';
  @State private agentKey: string = '';
  @State private agentProviderIndex: number = 0;
  @State private agentModels: string[] = [];
  @State private agentModel: string = '';
  @State private agentKeyInput: string = '';
  @State private agentConfigurationError: string = '';
  @State private agentConfigurationBusy: boolean = false;
  @State private agentKeyMutationBusy: boolean = false;
  @State private agentRegionUnavailable: boolean = false;
  private agentConfigurationEpoch: number = 0;
  @State private agentConsent: boolean = false;
  @State private agentLines: AgentLine[] = [];
  private agentSequence: number = 0;
  private agentVisualRun: number = 0;
  private agentScroller: Scroller = new Scroller();
  private privacy: HostedPrivacy = new HostedPrivacy();
  private pageAlive: boolean = false;
  private privacyObserved: boolean = false;
  private privacyRequested: boolean = false;
  @State private privacyAgreed: boolean = false;
  @State private privacyBusy: boolean = false;
  @State private privacyError: string = '';
  @StorageLink('privacyForeground') @Watch('checkPrivacy') private privacyForeground: number = 0;
  // The game opens once the bundled resources are ready.
  @State private opened: boolean = false;
  @State private stats: NativeStatus = new NativeStatus();
  @State private sizeAxis: number = 0;
  @State private sizeValue: number = 64;
  @State private sizeVisible: boolean = false;
  @State private safeBottom: number = 0;
  @State private rootWidth: number = 360;
  @State private anchorX: number = 0;
  @State private anchorY: number = 0;
  private timer: number = -1;
  private canvasLayoutTimer: number = -1;
  private fileBusy: boolean = false;
  // In-app pattern library shown by the GoL open/save buttons.
  @State private libraryVisible: boolean = false;
  @State private librarySave: boolean = false;
  @State private patterns: PatternFile[] = [];
  @State private saveName: string = '';
  @State private librarySearch: string = '';
  // '' is the folder list; 'saved' or a category id is an opened folder.
  @State private libraryFolder: string = '';
  private libraryHandled: boolean = false;
  private libraryRows: LibraryRows = new LibraryRows();
  private builtins?: BuiltinPattern[];
  private request: number = 0;
  private captureStarted: boolean = false;
  private captureWaiting: boolean = false;
  @State private areaWidth: number = 1;
  @State private areaHeight: number = 1;
  private lastX: number = 0;
  private lastY: number = 0;
  private distance: number = 0;
  private button: number = -1;
  private multi: boolean = false;
  private shownError: string = '';
  private win?: window.Window;
  private context(): common.UIAbilityContext { return this.getUIContext().getHostContext() as common.UIAbilityContext; }
  // A localized string resource, with %s/%d arguments.
  private text(name: string, ...args: (string | number)[]): string {
    return this.context().resourceManager.getStringByNameSync(name, ...args);
  }
  private send(c: NativeCommand): void {
    if (AppStorage.get<boolean>('privacyNativeReady')) native.command(JSON.stringify(c));
  }

  aboutToAppear(): void {
    this.pageAlive = true;
    this.agent.zh = this.context().config.language?.startsWith('zh') ?? true;
    this.agent.changed = () => {
      this.agentRegionUnavailable = this.agent.provider === 'openai' && AgentNetworkState.openAIUnavailable;
      if (this.agentSmokeStarted && (this.agent.trace.length !== this.agentTraceCount || !this.agent.busy)) {
        this.agentTraceCount = this.agent.trace.length;
        const proof = JSON.stringify({ model: this.agent.model, busy: this.agent.busy, tools: this.agent.trace, messages: this.agent.lines });
        const progressFile = fs.openSync(`${this.context().filesDir}/AgentProgress.json`, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        fs.writeSync(progressFile.fd, proof); fs.closeSync(progressFile);
        if (!this.agent.busy) {
          const f = fs.openSync(`${this.context().filesDir}/AgentSmoke.json`, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          fs.writeSync(f.fd, proof); fs.closeSync(f);
        }
      }
      if (!this.agentBusy && this.agent.busy) {
        this.agentVisualRun++;
        this.agentVisible = false; this.agentOutcome = '';
      }
      if (this.agentBusy && !this.agent.busy) {
        if (this.agentSmokeStarted) this.win?.setWindowKeepScreenOn(false);
        this.agentVisualRun++;
        this.endAgentPreview(); this.research.hide();
        this.agentOutcome = this.agent.progress;
      }
      this.agentBusy = this.agent.busy; this.agentProgress = this.agent.progress;
      const messageChanged = this.agentLines.length !== this.agent.lines.length || this.agentLive !== this.agent.liveResponse;
      this.agentLines = this.agent.lines.slice();
      this.agentLive = this.agent.liveResponse;
      this.agentActivities = this.agent.activities.slice();
      const last = this.agentActivities[this.agentActivities.length-1];
      this.agentElapsed = last ? Math.floor((Date.now()-last.started)/1000) : 0;
      if (messageChanged && this.agentVisible) setTimeout((): void => { this.agentScroller.scrollEdge(Edge.Bottom); }, 0);
    };
    this.research.visualChanged = (value: string) => this.queueAgentPreview(value);
    this.agent.cancelResearch = () => {
      this.send({ type: 'agentCancel' });
      this.send({ type: 'agent', request: ++this.agentSequence, payload: '{"action":"view_stop","value":0}' });
      this.endAgentPreview(); this.research.cancel();
    };
    this.agent.execute = (name: string, args: AgentArgs) => this.agentTool(name, args);
    this.loadAgentAssets();
    // Subscribe before querying so agreement during startup cannot be missed.
    this.privacy.observe(() => this.checkPrivacy()).then(() => {
      if (!this.pageAlive) return;
      this.privacyObserved = true;
      this.checkPrivacy();
    })
      .catch(() => { this.privacyError = this.text('privacy_unavailable'); });
  }

  private checkPrivacy(): void {
    if (!this.pageAlive || !this.privacyObserved) return;
    try {
      const agreed = this.privacy.isAgreed();
      this.privacyError = '';
      if (agreed && !this.privacyAgreed) {
        this.privacyAgreed = true;
        this.startGame();
      } else if (!agreed && this.privacyAgreed) {
        this.agent.cancel();
        this.stopGame();
      }
      if (!agreed && !this.privacyRequested) this.requestPrivacy();
    } catch (e) {
      if (this.privacyAgreed) this.stopGame();
      this.privacyError = this.text('privacy_unavailable');
    }
  }

  private async requestPrivacy(): Promise<void> {
    if (!this.pageAlive || this.privacyBusy) return;
    this.privacyRequested = true;
    this.privacyBusy = true;
    this.privacyError = '';
    try {
      if (!this.privacyObserved) {
        await this.privacy.observe(() => this.checkPrivacy());
        this.privacyObserved = true;
      }
      await this.privacy.request(this.context());
      if (!this.pageAlive) return;
      this.checkPrivacy();
      if (!this.privacyAgreed && this.privacyError.length === 0) {
        await this.context().terminateSelf();
      }
    } catch (e) { this.privacyError = this.text('privacy_unavailable'); }
    finally { this.privacyBusy = false; }
  }

  private async showPrivacy(): Promise<void> {
    try { await this.privacy.showPolicy(this.context()); }
    catch (e) { this.alert(this.text('privacy_title'), this.text('privacy_unavailable')); }
  }

  private confirmRevoke(): void {
    this.getUIContext().showAlertDialog({
      title: this.text('privacy_revoke'), message: this.text('privacy_revoke_message'),
      primaryButton: { value: this.text('cancel'), action: () => {} },
      secondaryButton: { value: this.text('privacy_revoke'), action: () => {
        try {
          this.privacy.revoke();
          this.stopGame();
          this.context().terminateSelf().catch(() => { this.privacyError = this.text('privacy_exit_failed'); });
        } catch (e) { this.alert(this.text('privacy_title'), this.text('privacy_unavailable')); }
      } }
    });
  }

  private stopGame(): void {
    if (this.canvasLayoutTimer >= 0) clearInterval(this.canvasLayoutTimer);
    this.canvasLayoutTimer = -1;
    if (this.timer >= 0) clearInterval(this.timer);
    this.timer = -1;
    this.libraryHandled = true;
    this.libraryVisible = false;
    if (this.win) {
      this.win.off('avoidAreaChange');
      this.win.off('windowSizeChange');
      this.win = undefined;
    }
    this.agent.cancel();
    this.leave();
    this.privacyAgreed = false;
    AppStorage.setOrCreate('privacyNativeReady', false);
  }

  private startGame(): void {
    try {
      native.initialize(this.context().resourceManager, this.context().filesDir);
      AppStorage.setOrCreate('privacyNativeReady', true);
    } catch (e) {
      this.privacyAgreed = false;
      this.privacyError = this.text('game_error');
      this.alert(this.text('game_error'), `Initialization: ${e}`);
      return;
    }
    const startup = AppStorage.get<string>('gameStartupError') ?? '';
    if (startup.length > 0) this.alert(this.text('game_error'), startup);
    this.lastConfirmationRevision = 0;
    this.trackSafeArea();
    // Privacy agreement callbacks can run in the SDK window scope. Bind both
    // polling callbacks to this page so the first layout update targets its UI.
    const ui = this.getUIContext();
    // Read only five cached layout scalars at display cadence. Keep business JSON at 4 Hz.
    this.canvasLayoutTimer = setInterval(() => ui.runScopedTask(() => {
      // Privacy UI can obscure the ability during startup. Keep the cached
      // canvas bounds in sync independently of its foreground notification:
      // default full-screen bounds would put the capsule over the controls.
      // stopGame/aboutToDisappear dispose this timer with the page.
      const layout = native.canvasLayout();
      this.agentCanvasX = layout[0]; this.agentCanvasY = layout[1];
      this.agentCanvasWidth = layout[2]; this.agentCanvasHeight = layout[3];
      // Native opacity is already animated; do not restart a second animation.
      this.agentRulerInset = layout[4];
    }), 16);
    this.timer = setInterval(() => ui.runScopedTask(() => {
      const value = JSON.parse(native.status()) as NativeStatus;
      if (value.ready === undefined) return;
      this.stats = value;
      const researchTest = AppStorage.get<string>('researchSelftest') ?? '';
      if (researchTest.length > 0 && !this.researchTestStarted) {
        const f = fs.openSync(`${this.context().filesDir}/ResearchStartup.json`, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
        fs.writeSync(f.fd, JSON.stringify({ready: this.research.ready, engine: this.research.engine.length, frames: value.frames, toolCount: this.agent.tools.length, keyReady: this.agentKeyImported})); fs.closeSync(f);
      }
      if (value.ready && this.opened && researchTest.length > 0 && this.research.ready && this.research.engine.length > 0 && !this.researchTestStarted) {
        this.researchTestStarted = true; this.agent.busy = true; this.agentConsent = true; this.agent.progress = this.agent.text('验证原生研究画布…', 'Checking native research canvas…'); this.agent.changed();
        this.agentTool('research_script', { code: researchTest, language: 'python' }).then((result: string) => {
          const f = fs.openSync(`${this.context().filesDir}/ResearchSelftest.json`, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          fs.writeSync(f.fd, result); fs.closeSync(f); this.agent.busy = false; this.agent.progress = this.agent.text('已完成', 'Finished'); this.agent.changed();
        });
      }
      const smoke = AppStorage.get<string>('agentSmoke') ?? '';
      if (value.ready && this.opened && this.agentStoreScene && this.storeSceneRle.length > 0 && !this.storeSceneStarted) {
        this.storeSceneStarted = true;
        this.agentNative({action:'preview', rle:this.storeSceneRle}).then((result: string) => {
          this.agentVisible = true;
          const proof = fs.openSync(this.context().filesDir+'/StoreScene.json', fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
          fs.writeSync(proof.fd, JSON.stringify({fixture:true, networkRequests:0, provider:this.agent.provider, model:this.agent.model,
            language:this.agent.zh ? 'zh' : 'en', previewResult:result})); fs.closeSync(proof);
        });
      }
      if (value.ready && this.opened && smoke.length > 0 && !this.agentSmokeStarted && this.agentKeyImported && this.agentModel.length > 0 && this.research.ready) {
        this.agentSmokeStarted = true; this.agentVisible = true; this.agentConsent = true;
        this.agentInput = smoke; this.agentSend();
      }
      this.updateConfirmation(value);
      if (value.ready && !this.opened) this.open();
      if (value.sizeAxis !== this.sizeAxis) {
        this.sizeAxis = value.sizeAxis;
        this.sizeValue = value.sizeValue;
        this.sizeVisible = value.sizeAxis > 0;
      }
      if (this.opened && value.frames > 0 && !this.captureStarted) {
        this.captureStarted = true;
        const pattern = AppStorage.get<string>('capturePattern') ?? '';
        if (pattern.length > 0) {
          this.captureWaiting = true;
          this.fileBusy = true;
          this.send({ type: 'requestFile', value: 1 });
        } else {
          // Explicit capture zoom can inspect the restored canvas without
          // importing a pattern or changing any cells.
          const zoom = Number(AppStorage.get<string>('captureZoom') ?? '1');
          if (Number.isFinite(zoom) && zoom > 0 && zoom !== 1) {
            const view: AgentArgs = { action: 'view', value: Math.max(64 / 16384, Math.min(12, zoom)), x: 0, y: 0 };
            this.send({ type: 'agent', request: ++this.agentSequence, payload: JSON.stringify(view) });
          }
        }
      }
      if (this.captureWaiting && value.fileRequest === 1) {
        this.captureWaiting = false;
        this.prepareCapture();
      } else if (this.opened && value.fileRequest > 0 && !this.fileBusy) {
        this.fileAction(value.fileRequest);
      }
      this.showNativeError(value.error);
    }), 250);
  }
  aboutToDisappear(): void {
    this.agent.cancel();
    this.pageAlive = false;
    this.privacy.dispose();
    if (this.canvasLayoutTimer >= 0) clearInterval(this.canvasLayoutTimer);
    this.canvasLayoutTimer = -1;
    if (this.timer >= 0) clearInterval(this.timer);
    if (this.win) {
      this.win.off('avoidAreaChange');
      this.win.off('windowSizeChange');
    }
    this.leave();
    AppStorage.setOrCreate('privacyNativeReady', false);
  }

  // Layout is fullscreen with hidden system bars, like the iOS app. Content that
  // iOS keeps inside its safe area avoids the camera cutout and gesture strip here.
  private async trackSafeArea(): Promise<void> {
    try {
      const win = await window.getLastWindow(this.context());
      if (!this.pageAlive || !this.privacyAgreed) return;
      this.win = win;
      this.updateSafeArea();
      this.win.on('avoidAreaChange', () => this.updateSafeArea());
      this.win.on('windowSizeChange', () => this.updateSafeArea());
    } catch (e) { /* Without window metrics the layout keeps zero insets. */ }
  }
  private updateSafeArea(): void {
    if (!this.win) return;
    try {
      this.applySafeArea(this.win);
    } catch (e) { /* Keep the previous insets if the window is being torn down. */ }
  }
  private applySafeArea(win: window.Window): void {
    const ui = this.getUIContext();
    const rect = win.getWindowProperties().windowRect;
    const cutout = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
    const indicator = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
    const bottom = Math.max(indicator.bottomRect.height > 0 ? rect.height - indicator.bottomRect.top : 0,
      cutout.bottomRect.height > 0 ? rect.height - cutout.bottomRect.top : 0);
    // vp follows the current display density, unlike a percentage of the canvas.
    this.send({ type: 'layout', tablet: deviceInfo.deviceType === 'tablet', value: ui.vp2px(40),
      captureCellPixels: AppStorage.get<number>('captureCellPixels') ?? 0,
      x: rectEnd(cutout.leftRect.left, cutout.leftRect.width) / Math.max(1, rect.width),
      y: rectEnd(cutout.topRect.top, cutout.topRect.height) / Math.max(1, rect.height),
      right: cutout.rightRect.width > 0 ? (rect.width - cutout.rightRect.left) / Math.max(1, rect.width) : 0 });
    this.safeBottom = ui.px2vp(bottom);
    this.sendBottomInset();
  }
  // GoL keeps its lower controls above the gesture area plus 12 vp, as on iOS.
  private sendBottomInset(): void {
    if (this.areaHeight <= 1) return;
    const gesture = this.safeBottom > 0 ? this.safeBottom : HIDDEN_INDICATOR_VP;
    this.send({ type: 'bottomInset', value: (gesture + 12) / this.areaHeight });
  }

  private alert(title: string, message: string): void {
    this.getUIContext().showAlertDialog({
      title: title, message: message, autoCancel: false,
      confirm: { value: $r('app.string.ok'), action: () => {} }
    });
  }
  private showNativeError(error: string): void {
    if (error.length === 0 || error === this.shownError) return;
    this.shownError = error;
    this.alert(this.text('game_error'), error);
  }

  private lastConfirmationRevision: number = 0;
  private updateConfirmation(value: NativeStatus): void {
    if (value.confirmationRequest !== 0 && value.confirmationRevision !== this.lastConfirmationRevision)
      this.confirmDestructiveAction(value.confirmationRequest, value.confirmationRevision);
  }
  private confirmDestructiveAction(action: number, revision: number): void {
    this.lastConfirmationRevision = revision;
    let finished = false;
    const complete = (accepted: boolean): void => {
      if (finished) return;
      finished = true;
      this.send({ type: 'confirm', value: accepted, request:revision });
      // Revision distinguishes consecutive requests even if polling misses the idle state.
    };
    this.getUIContext().showAlertDialog({
      title: action === 3 ? this.agent.text('随机载入内置图案？', 'Load a random built-in pattern?') : this.text(action === 1 ? 'reset_canvas_title' : 'randomize_canvas_title'),
      message: action === 3 ? this.agent.text('这会用随机选中的内置图案替换当前画布。', 'This will replace the canvas with a randomly selected built-in pattern.') : this.text(action === 1 ? 'reset_canvas_message' : 'randomize_canvas_message'),
      autoCancel: true,
      cancel: () => complete(false),
      primaryButton: { value: $r('app.string.cancel'), action: () => complete(false) },
      secondaryButton: { value: action === 3 ? this.agent.text('载入','Load') : this.text(action === 1 ? 'reset_canvas' : 'randomize_canvas'),
        fontColor: DESTRUCTIVE, action: () => complete(true) }
    });
  }

  private open(): void {
    this.shownError = '';
    this.opened = true;
    this.button = -1; this.multi = false;
    const diagnostic = this.context().applicationInfo.debug && (AppStorage.get<string>('agentSmoke') ?? '').length > 0;
    if (diagnostic) this.win?.setWindowKeepScreenOn(true);
    this.send({ type: 'open', value: diagnostic || (AppStorage.get<string>('capturePattern') ?? '').length > 0, diagnostic });
    this.updateSafeArea();
    this.send({ type: 'icons', angle: this.portraitLocked ? this.gravityIconAngle : 0 });
    this.updateIconTracking();
  }
  private leave(): void {
    this.send({ type: 'stop' });
    this.opened = false; this.updateIconTracking(); this.sizeAxis = 0; this.sizeVisible = false; this.shownError = '';
  }
  private applySize(value: number): void {
    this.sizeValue = Math.max(2, Math.min(256, Math.round(value)));
    this.send({ type: 'size', axis: this.sizeAxis, value: this.sizeValue });
  }
  private closeSize(): void {
    this.sizeVisible = false;
    this.send({ type: 'dismissSize' });
  }
  private pointer(kind: number, x: number, y: number, value: number = 0): void {
    this.send({ type: 'input', kind: kind, x: x / this.areaWidth, y: y / this.areaHeight, value: value });
  }
  private touch(event: TouchEvent): void {
    const points = event.touches;
    if (event.type === TouchType.Cancel) {
      if (this.button >= 0) { this.pointer(5, 0, 0, 0); this.pointer(5, 0, 0, 1); }
      this.button = -1; this.multi = false; this.distance = 0;
      return;
    }
    const ending = event.type === TouchType.Up;
    // Every change of the finger count keeps the pointer where the game last saw
    // it: a jump while a drag is active would move the grid by the difference.
    if (points.length === 0 || (ending && points.length <= 1)) {
      // A two-finger gesture ends at its last midpoint, a single touch where it lifted.
      if (!this.multi && event.changedTouches.length > 0) {
        this.lastX = event.changedTouches[0].x; this.lastY = event.changedTouches[0].y;
      }
      if (this.button >= 0) this.pointer(2, this.lastX, this.lastY, this.button);
      this.button = -1; this.multi = false; this.distance = 0;
      return;
    }
    let x = points[0].x, y = points[0].y;
    let distance = 0;
    if (points.length >= 2) {
      x = (points[0].x + points[1].x) / 2;
      y = (points[0].y + points[1].y) / 2;
      distance = Math.hypot(points[1].x - points[0].x, points[1].y - points[0].y);
    }
    if (event.type === TouchType.Down && points.length === 1) {
      this.lastX = x; this.lastY = y;
      this.anchorX = x; this.anchorY = y;
      this.button = 0; this.pointer(1, x, y);
    } else if (points.length >= 2 && !this.multi) {
      // Cancel the one-finger press where that finger was, then start the
      // two-finger pan at the midpoint.
      if (this.button >= 0) { this.pointer(5, this.lastX, this.lastY, 0); this.pointer(5, this.lastX, this.lastY, 1); }
      this.multi = true;
      this.button = 1; this.pointer(1, x, y, 1);
    } else if (event.type === TouchType.Move && this.multi && points.length < 2) {
      // One finger of a two-finger gesture lifted: end it at the last midpoint.
      if (this.button >= 0) { this.pointer(2, this.lastX, this.lastY, this.button); this.button = -1; }
      return;
    } else if (event.type === TouchType.Move) {
      if (this.button >= 0) {
        this.pointer(0, x, y);
        if (this.distance > 0 && distance > 0) this.pointer(6, x, y, distance / this.distance);
      }
    }
    if (ending && this.button >= 0) {
      this.pointer(2, this.multi ? this.lastX : x, this.multi ? this.lastY : y, this.button);
      this.button = -1;
    }
    this.lastX = x; this.lastY = y; this.distance = distance;
  }
  private async completeFile(path: string): Promise<void> {
    this.request = Math.max(this.request, this.stats.fileRevision) + 1;
    const id = this.request;
    this.send({ type: 'file', path: path, request: id });
    for (let i = 0; i < 1200; i++) {
      await new Promise<void>((resolve) => setTimeout(resolve, 100));
      const value = JSON.parse(native.status()) as NativeStatus;
      if (value.fileRevision >= id) {
        if ((value.fileError ?? '').length > 0) {
          const invalid = value.fileError.startsWith('Pattern');
          throw new FileOperationError(invalid ? 'invalid_pattern_file' : 'file_operation_failed');
        }
        return;
      }
      if (!this.opened) return;
    }
    throw new FileOperationError('file_operation_failed');
  }
  // Invoked only after normal privacy consent, resource extraction and first frame.
  // Pattern import, camera pinch and sheets use the same paths as user actions.
  private async prepareCapture(): Promise<void> {
    try {
      const requestedName = AppStorage.get<string>('capturePattern') ?? '';
      // Cloud shell inputs can reject quoted names; keep explicit space-free aliases.
      const name = requestedName === 'pi-orbital' ? 'pi orbital' :
        requestedName === 'koks-galaxy' ? "Kok's galaxy" :
        requestedName === 'gosper-glider-gun' ? 'Gosper glider gun' : requestedName;
      const pattern = this.loadBuiltins().find((item: BuiltinPattern) => item.name === name);
      const contrastSingle = this.context().applicationInfo.debug && requestedName === 'contrast-single';
      if (!pattern && !contrastSingle) throw new FileOperationError('invalid_pattern_file');
      const path = `${this.context().cacheDir}/Capture.cells`;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try { fs.writeSync(file.fd, contrastSingle ? '!Single-cell contrast test\nO\n' : patternCells(pattern!)); } finally { fs.closeSync(file); }
      await this.completeFile(path);
      const zoom = Number(AppStorage.get<string>('captureZoom') ?? '1');
      if (Number.isFinite(zoom) && zoom > 0) {
        const view: AgentArgs = { action: 'view', value: Math.max(64 / 16384, Math.min(12, zoom)), x: 0, y: 0 };
        this.send({ type: 'agent', request: ++this.agentSequence, payload: JSON.stringify(view) });
      }
      if (AppStorage.get<boolean>('liveLightning') === true) {
        this.send({ type: 'agent', request: ++this.agentSequence, payload: JSON.stringify({ action: 'speed', value: 3 }) });
        this.send({ type: 'agent', request: ++this.agentSequence, payload: JSON.stringify({ action: 'play', value: 1 }) });
      }
      const panel = AppStorage.get<string>('capturePanel') ?? '';
      const steps = AppStorage.get<number>('captureStepsPerFrame') ?? 0;
      const frames = AppStorage.get<number>('captureFrames') ?? 0;
      if (this.context().applicationInfo.debug && steps > 0 && frames > 0) {
        this.send({ type: 'captureLightning', value: steps, frames });
      }
      if (panel === 'library' || panel === 'save') {
        this.send({ type: 'requestFile', value: panel === 'save' ? 2 : 1 });
      }
    } catch (e) {
      try { await this.completeFile(''); } catch (cancelError) { /* Report the capture setup error below. */ }
      this.alert(this.text('game_error'), this.text('invalid_pattern_file'));
    } finally { this.fileBusy = false; }
  }

  private patternDirectory(): string {
    const directory = `${this.context().filesDir}/patterns`;
    if (!fs.accessSync(directory)) fs.mkdirSync(directory);
    return directory;
  }
  private refreshPatterns(): void {
    // Store fixtures must not depend on or reveal the device owner's saves.
    // Only the debug capture view is isolated; no files are changed.
    if (this.context().applicationInfo.debug &&
      (AppStorage.get<string>('capturePattern') ?? '').length > 0) {
      this.patterns = [];
      return;
    }
    const directory = this.patternDirectory();
    this.patterns = fs.listFileSync(directory)
      .filter((file: string) => file.toLowerCase().endsWith('.cells'))
      .map((file: string): PatternFile => ({ name: file.slice(0, -6), modified: fs.statSync(`${directory}/${file}`).mtime }))
      .sort((a: PatternFile, b: PatternFile) => b.modified - a.modified);
  }
  private loadBuiltins(): BuiltinPattern[] {
    if (this.builtins === undefined) {
      try {
        const text = fs.readTextSync(`${this.stats.resources}/Patterns/library.json`);
        this.builtins = (JSON.parse(text) as PatternDocument).patterns;
      } catch (e) {
        this.builtins = [];
      }
    }
    return this.builtins;
  }
  // Saved patterns first, then the built-in library by category, filtered by the search text.
  private folderTitle(folder: string): string {
    return this.text(folder === 'saved' ? 'my_patterns' : `category_${folder}`);
  }
  // The library opens on a folder list: saved patterns in "My Patterns", then one
  // folder per built-in category. Searching the list spans every folder;
  // searching an opened folder filters only that folder.
  private rebuildRows(): void {
    const query = this.librarySearch.trim().toLowerCase();
    const matches = (name: string): boolean => query.length === 0 || name.toLowerCase().includes(query);
    const rows: LibraryRow[] = [];
    const folder = this.librarySave ? 'saved' : this.libraryFolder;
    const builtins = this.librarySave ? [] : this.loadBuiltins();
    if (folder === '' && query.length === 0) {
      rows.push({ key: 'f:saved', folder: 'saved', title: this.folderTitle('saved'), count: this.patterns.length });
      for (const category of CATEGORY_ORDER) {
        const count = builtins.filter((pattern: BuiltinPattern) => pattern.category === category).length;
        rows.push({ key: `f:${category}`, folder: category, title: this.folderTitle(category), count: count });
      }
      this.libraryRows.set(rows);
      return;
    }
    const grouped = folder === '';
    if (folder === '' || folder === 'saved') {
      const saved = this.patterns.filter((pattern: PatternFile) => matches(pattern.name));
      if (grouped && saved.length > 0) rows.push({ key: 'h:saved', header: `${this.folderTitle('saved')} · ${saved.length}` });
      saved.forEach((pattern: PatternFile) => rows.push({ key: `s:${pattern.name}`, saved: pattern }));
    }
    for (const category of CATEGORY_ORDER) {
      if (folder !== '' && folder !== category) continue;
      const items = builtins.filter((pattern: BuiltinPattern) => pattern.category === category && matches(pattern.name));
      if (items.length === 0) continue;
      if (grouped) rows.push({ key: `h:${category}`, header: `${this.folderTitle(category)} · ${items.length}` });
      items.forEach((pattern: BuiltinPattern) => rows.push({ key: `b:${category}:${pattern.name}`, builtin: pattern }));
    }
    this.libraryRows.set(rows);
  }
  private openFolder(folder: string): void {
    this.libraryFolder = folder;
    this.librarySearch = '';
    this.rebuildRows();
  }
  // Opening or saving starts in the app's own pattern library; the system
  // document picker is one link away.
  private fileAction(action: number): void {
    this.fileBusy = true;
    if (action === 3) {
      const patterns = this.loadBuiltins();
      if (patterns.length > 0) this.openBuiltin(patterns[Math.floor(Math.random()*patterns.length)]);
      else this.finishFile(async () => {
        await this.completeFile('');
        this.alert(this.text('game_error'),this.agent.text('无法读取内置图案。','Built-in patterns are unavailable.'));
      });
      return;
    }
    this.libraryHandled = false;
    this.librarySave = action !== 1;
    this.librarySearch = '';
    this.libraryFolder = '';
    try {
      this.refreshPatterns();
    } catch (e) {
      this.patterns = [];
    }
    this.rebuildRows();
    const now = new Date();
    this.saveName = `Life ${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())} ` +
      `${pad(now.getHours())}.${pad(now.getMinutes())}.${pad(now.getSeconds())}`;
    if ((AppStorage.get<string>('capturePanel') ?? '') === 'save') {
      const captureName = AppStorage.get<string>('captureSaveName') ?? '';
      if (captureName.length > 0) this.saveName = captureName;
    }
    this.libraryVisible = true;
  }
  // Runs one choice from the library after closing it; cancelling reaches the
  // game as an empty path, exactly like a dismissed system picker.
  private async finishFile(work: () => Promise<void>): Promise<void> {
    this.libraryHandled = true;
    this.libraryVisible = false;
    try {
      await work();
    } catch (e) {
      // CompleteHostedFile already restores the game after a parse failure.
      // Only cancel if the picker/IO failed before delivering a result.
      const status = JSON.parse(native.status()) as NativeStatus;
      if (status.fileRequest > 0) {
        try { await this.completeFile(''); } catch (cancelError) { /* Keep the original error. */ }
      }
      this.alert(this.text('game_error'), this.text(e instanceof FileOperationError ? e.resourceKey : 'file_operation_failed'));
    }
    finally { this.fileBusy = false; }
  }
  // The built-in patterns' license (CC BY-SA 3.0), from the library footer.
  private openLicense(): void {
    this.context().openLink(LEXICON_LICENSE).catch(() => { /* The address stays readable in the footer. */ });
  }
  private libraryDismissed(): void {
    if (this.libraryHandled) return;
    this.libraryHandled = true;
    this.finishFile(() => this.completeFile(''));
  }
  private openPattern(pattern: PatternFile): void {
    this.finishFile(() => this.completeFile(`${this.patternDirectory()}/${pattern.name}.cells`));
  }
  private openBuiltin(pattern: BuiltinPattern): void {
    this.finishFile(async () => {
      const path = `${this.context().cacheDir}/Builtin.cells`;
      const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try { fs.writeSync(file.fd, patternCells(pattern)); } finally { fs.closeSync(file); }
      await this.completeFile(path);
    });
  }
  private savePattern(name: string): void {
    const base = patternName(name);
    if (base.length === 0) { this.alert(this.text('save_pattern'), this.text('enter_file_name')); return; }
    const save = () => this.finishFile(() => this.completeFile(`${this.patternDirectory()}/${base}.cells`));
    if (!this.patterns.some((pattern: PatternFile) => pattern.name === base)) { save(); return; }
    this.getUIContext().showAlertDialog({
      title: $r('app.string.replace_pattern'), message: this.text('replace_exists', base), autoCancel: true,
      primaryButton: { value: $r('app.string.cancel'), action: () => {} },
      secondaryButton: { value: $r('app.string.replace'), fontColor: DESTRUCTIVE, action: () => save() }
    });
  }
  private deletePattern(pattern: PatternFile): void {
    try {
      fs.unlinkSync(`${this.patternDirectory()}/${pattern.name}.cells`);
      this.refreshPatterns();
      this.rebuildRows();
    } catch (e) { this.alert(this.text('game_error'), this.text('file_operation_failed')); }
  }
  private systemFile(): void {
    const save = this.librarySave;
    this.finishFile(async () => {
      const temp = `${this.context().cacheDir}/Life.cells`;
      const dialog = new picker.DocumentViewPicker(this.context());
      if (!save) {
        const options = new picker.DocumentSelectOptions(); options.maxSelectNumber = 1;
        const uris = (await dialog.select(options)) ?? [];
        if (uris.length === 0) { await this.completeFile(''); return; }
        const file = fs.openSync(uris[0], fs.OpenMode.READ_ONLY);
        try { await fs.copyFile(file.fd, temp); } finally { fs.closeSync(file); }
        await this.completeFile(temp);
      } else {
        await this.completeFile(temp);
        const options = new picker.DocumentSaveOptions(); options.newFileNames = ['Life.cells'];
        const uris = (await dialog.save(options)) ?? [];
        if (uris.length > 0) {
          const file = fs.openSync(uris[0], fs.OpenMode.READ_WRITE);
          try { await fs.copyFile(temp, file.fd); } finally { fs.closeSync(file); }
        }
      }
    });
  }

  // ---- Grid size popover ----

  @Builder
  private stepper() {
    Row() {
      Row() { SymbolGlyph($r('sys.symbol.minus')).fontSize(17).fontColor([LABEL]) }
        .width(47).height(32).justifyContent(FlexAlign.Center).onClick(() => this.adjust(-1))
      Divider().vertical(true).height(18).strokeWidth(1).color('#5A5A5E')
      Row() { SymbolGlyph($r('sys.symbol.plus')).fontSize(17).fontColor([LABEL]) }
        .width(47).height(32).justifyContent(FlexAlign.Center).onClick(() => this.adjust(1))
    }.backgroundColor(FILL).borderRadius(16)
  }
  private adjust(delta: number): void {
    this.applySize(this.sizeValue + delta);
  }

  @Builder
  private surface() {
    XComponent({ id: 'gameSurface', type: XComponentType.SURFACE, libraryname: 'gameoflife' })
      .width('100%').height('100%')
    // Native-library XComponents dispatch touch to C++; a sibling ArkUI
    // input layer keeps all multi-touch handling in the shared UI adapter.
    Column() {}.width('100%').height('100%').backgroundColor('#00000000')
      .hitTestBehavior(HitTestMode.Block)
      .onTouch((event: TouchEvent) => this.touch(event))
    // Anchor for the size popover at the tapped readout, like the iOS popover source.
    Column().width(1).height(1).position({ x: this.anchorX, y: this.anchorY }).hitTestBehavior(HitTestMode.None)
      .bindPopup(this.sizeVisible, {
        builder: this.sizePicker(),
        placement: Placement.Top,
        enableArrow: true,
        autoCancel: true,
        popupColor: '#F22C2C2E',
        backgroundBlurStyle: BlurStyle.NONE,
        radius: 26,
        width: Math.min(340, this.rootWidth - 24),
        onStateChange: (e: PopupStateChangeParam) => { if (!e.isVisible && this.sizeVisible) this.closeSize(); }
      })
  }

  @Builder
  private sizePicker() {
    Column({ space: 16 }) {
      Row() {
        Text(this.sizeAxis === 1 ? $r('app.string.grid_width') : $r('app.string.grid_height')).fontSize(17).fontWeight(600).fontColor(LABEL)
        Blank()
        Text($r('app.string.done')).fontSize(17).fontColor(TINT).onClick(() => { this.applySize(this.sizeValue); this.closeSize(); })
      }.width('100%')
      Row() {
        Text(`${this.sizeValue}`).fontSize(22).fontColor(LABEL).fontFeature('"tnum" on')
        Blank()
        this.stepper()
      }.width('100%')
      // Resize the grid once scrubbing ends instead of rebuilding cells on every move.
      Slider({ value: this.sizeValue, min: 2, max: 256, step: 1 })
        .selectedColor(TINT).trackColor('#48484A').blockColor('#FFFFFF').trackThickness(4)
        .onChange((value: number, mode: SliderChangeMode) => {
          this.sizeValue = Math.round(value);
          if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) this.applySize(value);
        })
        .accessibilityText(this.text(this.sizeAxis === 1 ? 'grid_width' : 'grid_height'))
      Row() {
        Text('2').fontSize(12).fontColor(SECONDARY)
        Blank()
        Text('256').fontSize(12).fontColor(SECONDARY)
      }.width('100%')
    }.padding(20).width('100%')
  }

  // ---- Pattern library (open/save start here, not in the system picker) ----

  @Builder
  private patternDelete(pattern: PatternFile) {
    Row() { Text($r('app.string.delete')).fontSize(17).fontColor(LABEL) }
    .width(80).height('100%').justifyContent(FlexAlign.Center).backgroundColor(DESTRUCTIVE)
    .onClick(() => this.deletePattern(pattern))
  }

  @Builder
  private libraryRow(row: LibraryRow) {
    if (row.folder !== undefined) {
      Row({ space: 12 }) {
        SymbolGlyph(row.folder === 'saved' ? $r('sys.symbol.folder_fill') : $r('sys.symbol.folder'))
          .fontSize(22).fontColor([TINT])
        Text(row.title).fontSize(17).fontColor(LABEL).layoutWeight(1)
        Text(`${row.count}`).fontSize(17).fontColor(SECONDARY)
        SymbolGlyph($r('sys.symbol.chevron_right')).fontSize(16).fontColor([SECONDARY])
      }
      .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 }).backgroundColor(SHEET_ROW)
      .border({ width: { bottom: 0.5 }, color: SEPARATOR })
    } else if (row.header !== undefined) {
      Text(row.header).fontSize(15).fontWeight(600).fontColor(HEADER)
        .width('100%').padding({ left: 16, right: 16, top: 18, bottom: 8 })
    } else {
      Row({ space: 12 }) {
        SymbolGlyph(row.saved ? $r('sys.symbol.doc_text') : $r('sys.symbol.square_grid_2x2'))
          .fontSize(20).fontColor([TINT])
        Column({ space: 2 }) {
          Text(row.saved ? row.saved.name : row.builtin!.name).fontSize(17).fontColor(LABEL)
            .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(row.saved ? patternDate(row.saved.modified) : patternDetail(row.builtin!, (name: string): string => this.text(name)))
            .fontSize(13).fontColor(SECONDARY)
        }.alignItems(HorizontalAlign.Start).layoutWeight(1)
      }
      .width('100%').padding({ left: 16, right: 16, top: 10, bottom: 10 }).backgroundColor(SHEET_ROW)
      .border({ width: { bottom: 0.5 }, color: SEPARATOR })
    }
  }

  @Builder
  private patternLibrary() {
    Column() {
      if (this.librarySave) {
        Row({ space: 12 }) {
          TextInput({ text: this.saveName, placeholder: $r('app.string.file_name') })
            .layoutWeight(1).height(40).fontSize(17).fontColor(LABEL).placeholderColor(SECONDARY)
            .backgroundColor(FILL).borderRadius(10).caretColor(TINT)
            .onChange((value: string) => { this.saveName = value; })
            .onSubmit(() => this.savePattern(this.saveName))
          Text($r('app.string.save')).fontSize(17).fontWeight(600).fontColor(TINT).onClick(() => this.savePattern(this.saveName))
        }.width('100%').padding({ left: 16, right: 16, bottom: 4 })
      } else {
        if (this.libraryFolder.length > 0) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.chevron_left')).fontSize(18).fontColor([TINT])
            Text($r('app.string.all_folders')).fontSize(17).fontColor(TINT)
            Blank()
            Text(this.folderTitle(this.libraryFolder)).fontSize(17).fontWeight(600).fontColor(LABEL)
          }
          .width('100%').padding({ left: 16, right: 16, bottom: 10 })
          .onClick(() => this.openFolder(''))
        }
        Search({ value: this.librarySearch,
          placeholder: this.libraryFolder.length > 0 ?
            this.text('search_in_folder', this.folderTitle(this.libraryFolder)) : this.text('search_all') })
          .height(40).margin({ left: 16, right: 16 }).backgroundColor(FILL).fontColor(LABEL)
          .placeholderColor(SECONDARY).textFont({ size: 17 })
          .onChange((value: string) => { this.librarySearch = value; this.rebuildRows(); })
      }
      List() {
        LazyForEach(this.libraryRows, (row: LibraryRow) => {
          ListItem() { this.libraryRow(row) }
          .swipeAction(row.saved ? { end: this.patternDelete(row.saved) } : {})
          .onClick(() => {
            if (row.folder !== undefined) this.openFolder(row.folder);
            else if (row.saved) { if (this.librarySave) this.savePattern(row.saved.name); else this.openPattern(row.saved); }
            else if (row.builtin) this.openBuiltin(row.builtin);
          })
        }, (row: LibraryRow) => row.key)
        ListItem() {
          Text(this.librarySave ? '' : this.text('lexicon_credit'))
            .fontSize(12).fontColor(SECONDARY).padding({ left: 16, right: 16, top: 12, bottom: 12 })
            .onClick(() => { if (!this.librarySave) this.openLicense(); })
        }
      }
      .cachedCount(8).scrollBar(BarState.Auto).edgeEffect(EdgeEffect.Spring).layoutWeight(1).width('100%')
      Text(this.agent.text('投诉与反馈 · support@lazyjazz.net', 'Complaints & feedback · support@lazyjazz.net'))
        .fontSize(14).fontColor(TINT).copyOption(CopyOptions.LocalDevice).padding(10)
        .onClick(() => this.openSupportEmail())
      Row({ space: 24 }) {
        Text($r('app.string.privacy_title')).fontSize(14).fontColor(TINT)
          .padding(10).onClick(() => this.showPrivacy())
        Text($r('app.string.privacy_revoke')).fontSize(14).fontColor(SECONDARY)
          .padding(10).onClick(() => this.confirmRevoke())
      }.justifyContent(FlexAlign.Center).width('100%')
      Text(this.librarySave ? $r('app.string.save_to_files') : $r('app.string.open_from_files'))
        .fontSize(17).fontColor(TINT).padding({ top: 14, bottom: 14 + this.safeBottom })
        .onClick(() => this.systemFile())
    }.width('100%').height('100%')
  }

  // ---- Game page (iOS GamesView) ----

  private canvasArea(area: Area): void {
    // Fold/rotation invalidates coordinates of any gesture still in flight.
    if (this.button >= 0) { this.pointer(5, 0, 0, 0); this.pointer(5, 0, 0, 1); }
    this.button = -1; this.multi = false; this.distance = 0;
    this.closeSize();
    this.agentDragX = 0; this.agentDragY = 0;
    this.areaWidth = Number(area.width); this.areaHeight = Number(area.height);
    this.updateSafeArea();
    this.sendBottomInset();
  }

  private async agentRaw(name: string): Promise<string> {
    const bytes = await this.context().resourceManager.getRawFileContent(name);
    return new util.TextDecoder('utf-8').decodeToString(bytes);
  }
  private async loadAgentAssets(): Promise<void> {
    try {
      this.agent.tools = JSON.parse(await this.agentRaw('agent-tools.json')) as Object[];
      this.agent.systemPrompt = await this.agentRaw(this.agent.zh ? 'agent-system-zh.txt' : 'agent-system-en.txt');
      this.research.engine = await this.agentRaw('hashlife/life.js') + '\n' + await this.agentRaw('hashlife/adapter.js');
      if (this.context().applicationInfo.debug && AppStorage.get<boolean>('captureOpenAIRegion')) {
        // Capture the real settings sheet without loading or changing saved credentials.
        this.agentStoreScene = true; this.agentProviderIndex = 1;
        this.agent.provider = 'openai'; this.agentVisible = true;
        this.agentRegionUnavailable = true;
        this.agentSettings = true;
        return;
      }
      if (this.context().applicationInfo.debug && AppStorage.get<boolean>('storeAgentScene')) {
        const scene = JSON.parse(await this.agentRaw('store-agent-scene.json')) as StoreAgentScene;
        const text = this.agent.zh ? scene.zh : scene.en;
        this.agentStoreScene = true; this.storeSceneRle = scene.rle;
        this.agentProviderIndex = text.provider === 'openai' ? 1 : 0;
        this.agent.provider = text.provider; this.agent.model = text.model;
        this.agentModel = text.model; this.agentModels = [text.model];
        this.agent.lines = [{role:'user',text:text.prompt},{role:'assistant',text:text.reply}];
        this.agent.progress = text.progress; this.agent.busy = true;
        this.agent.changed(); this.agentElapsed = scene.elapsedSeconds; this.agentVisible = true;
        return;
      }
      if (this.context().applicationInfo.debug) {
        const path = this.context().filesDir + '/AgentProviderTest.json';
        if (fs.accessSync(path)) {
          try {
            const value = JSON.parse(fs.readTextSync(path)) as AgentDiagnosticConfig;
            const index = value.provider === 'openai' ? 1 : value.provider === 'deepseek' ? 0 : -1;
            if (index >= 0) {
              await AgentKeyStore.save(AGENT_PROVIDERS[index], value.key);
              this.agentPreferences().putSync('provider', index);
              this.agentPreferences().putSync('model.'+value.provider, value.model);
              await this.agentPreferences().flush();
            }
          } finally { fs.unlinkSync(path); }
        }
      }
      this.agentDockTop = this.agentPreferences().getSync('dockTop',false) as boolean;
      const selected = this.agentPreferences().getSync('provider',this.agent.zh ? 0 : 1) as number;
      await this.selectAgentProvider(selected === 1 ? 1 : 0, false);
    } catch (error) { this.agentProgress = this.agent.text('研究工具初始化失败', 'Research tools failed to initialize'); console.error('Agent asset load: ' + (error as Error).message); }
  }

  private agentPreferences(): preferences.Preferences {
    return preferences.getPreferencesSync(this.context(), {name:'agent-settings'});
  }
  private setAgentConsent(allowed: boolean, index: number = this.agentProviderIndex): void {
    const prefs = this.agentPreferences();
    prefs.putSync('consent.v1.'+AGENT_PROVIDERS[index].id, allowed);
    prefs.flush();
    if (index === this.agentProviderIndex) {
      this.agentConsent = allowed;
      this.agent.consent = allowed;
      if (!allowed) this.agent.cancel();
    }
  }
  private async selectAgentProvider(index: number, prompt: boolean = true): Promise<void> {
    if (this.agentStoreScene) return;
    this.agent.resetConversation();
    this.agentConsent = this.agentPreferences().getSync('consent.v1.'+AGENT_PROVIDERS[index].id, false) as boolean;
    this.agent.consent = this.agentConsent;
    if (prompt) { this.agentPreferences().putSync('provider', index); this.agentPreferences().flush(); }
    this.agentProviderIndex = index; this.agentModels = []; this.agentModel = ''; this.agentKey = '';
    this.agentKeyInput = ''; this.agentConfigurationError = '';
    this.agentConfigurationBusy = true;
    const epoch = ++this.agentConfigurationEpoch;
    const provider = AGENT_PROVIDERS[index];
    this.agent.provider = provider.id; this.agent.baseURL = provider.baseURL;
    this.agentRegionUnavailable = provider.id === 'openai' && AgentNetworkState.openAIUnavailable;
    try {
      const key = await AgentKeyStore.read(provider);
      if (epoch !== this.agentConfigurationEpoch) return;
      this.agentKey = key; this.agentKeyImported = key.length > 0;
      if (!key.length) { if (prompt) this.agentSettings = true; return; }
      const models = await agentModels(provider, key, this.agent.zh);
      if (epoch !== this.agentConfigurationEpoch) return;
      this.agentModels = models;
      const previous = this.agentPreferences().getSync('model.'+provider.id, '') as string;
      const preferred = provider.id === 'deepseek' ? ['deepseek-flash'] : ['gpt-6.2-astra', 'gpt-6.2-sol', 'gpt-5.4'];
      this.agentModel = models.includes(previous) ? previous : (preferred.find((model: string) => models.includes(model)) ?? models[models.length-1] ?? '');
      this.agent.model = this.agentModel;
      if (!models.length) this.agentConfigurationError = this.agent.text('没有可用的对话模型', 'No chat models are available');
    } catch (error) {
      if (epoch === this.agentConfigurationEpoch) this.agentRegionUnavailable = provider.id === 'openai' && AgentNetworkState.openAIUnavailable;
      if (epoch === this.agentConfigurationEpoch) this.agentConfigurationError = (error as Error).message === 'Secure credential storage failed'
        ? this.agent.text('无法读取安全保存的密钥，请重试。', 'Could not read the securely stored key. Please retry.') : agentServiceErrorMessage((error as Error).message, this.agent.zh);
    } finally {
      if (epoch === this.agentConfigurationEpoch) this.agentConfigurationBusy = false;
    }
  }
  private async saveAgentKey(): Promise<void> {
    if (this.agentKeyMutationBusy || !this.agentKeyInput.trim().length) return;
    const index = this.agentProviderIndex;
    const epoch = this.agentConfigurationEpoch;
    const key = this.agentKeyInput.trim();
    this.agentKeyMutationBusy = true;
    try {
      await AgentKeyStore.save(AGENT_PROVIDERS[index], key);
      if (epoch !== this.agentConfigurationEpoch) return;
      this.agentKeyInput = '';
      await this.selectAgentProvider(index, false);
    } catch (_) {
      if (epoch === this.agentConfigurationEpoch) this.agentConfigurationError = this.agent.text('无法安全保存密钥，请重试。', 'Could not securely save the key. Please retry.');
    } finally { this.agentKeyMutationBusy = false; }
  }
  private confirmDeleteAgentKey(): void {
    const index = this.agentProviderIndex;
    this.getUIContext().showAlertDialog({
      title: this.agent.text('删除 API Key？', 'Delete API key?'),
      message: this.agent.text('将从此设备移除 ', 'Remove the ')+AGENT_PROVIDERS[index].title+
        this.agent.text(' 的密钥。再次使用时需要重新填写，不会注销服务商账户。', ' key from this device. You will need to enter it again to use this provider. Your provider account is unaffected.'),
      primaryButton: {value:this.agent.text('取消','Cancel'), action:()=>{}},
      secondaryButton: {value:this.agent.text('删除','Delete'), fontColor:DESTRUCTIVE,
        action:()=>{ if (this.agentProviderIndex === index) this.deleteAgentKey(); }}
    });
  }
  private async deleteAgentKey(): Promise<void> {
    if (this.agentKeyMutationBusy) return;
    const index = this.agentProviderIndex;
    const epoch = this.agentConfigurationEpoch;
    this.agentKeyMutationBusy = true;
    try {
      await AgentKeyStore.remove(AGENT_PROVIDERS[index]);
      this.setAgentConsent(false, index);
      if (epoch === this.agentConfigurationEpoch) await this.selectAgentProvider(index, false);
    } catch (_) {
      if (epoch === this.agentConfigurationEpoch) this.agentConfigurationError = this.agent.text('删除密钥失败，请重试。', 'Could not delete the key. Please retry.');
    } finally { this.agentKeyMutationBusy = false; }
  }

  private agentVisibilityChanged(): void {
    this.updateIconTracking();
    if (!this.agentForeground) this.agent.cancel();
  }

  private async agentNative(args: AgentArgs): Promise<string> {
    const run = this.agentVisualRun;
    this.agentNativeInFlight++;
    try {
    const id = ++this.agentSequence;
    native.command(JSON.stringify({ type: 'agent', request: id, payload: JSON.stringify(args) }));
    for (let count = 0; count < 200; count++) {
      await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 50); });
      if (run !== this.agentVisualRun) return '{"ok":false,"error":"cancelled"}';
      const status = JSON.parse(native.status()) as NativeStatus;
      if (status.confirmationRequest !== 0) count = 0; // Wait for the person, not a tool timeout.
      if (status.agentId === id) {
        if (this.agent.busy && (args.action === 'template_save' || args.action === 'template_compose' || args.action === 'template_info')) {
          const result = JSON.parse(status.agentReply) as NativeTemplateResult;
          if (result.ok && args.name) this.showAgentTemplate(args.name);
        }
        return status.agentReply;
      }
      if (!this.pageAlive || !this.agent.busy) return '{"ok":false,"error":"cancelled"}';
    }
    return '{"ok":false,"error":"timeout_do_not_repeat_mutation"}';
    } finally { this.agentNativeInFlight--; }
  }

  private queueAgentPreview(value: string): void {
    if (!this.agent.busy) return;
    this.agentPreviewPending = value;
    if (this.agentPreviewTimer >= 0) return;
    const run = this.agentVisualRun;
    this.agentPreviewTimer = setTimeout(() => {
      this.agentPreviewTimer = -1;
      if (!this.agent.busy || run !== this.agentVisualRun) { this.agentPreviewPending = ''; return; }
      const frame = this.agentPreviewPending;
      if (this.agentNativeInFlight > 0) { this.queueAgentPreview(frame); return; }
      this.agentPreviewPending = '';
      const data = JSON.parse(frame) as AgentArgs;
      if (typeof data.rle === 'string') this.send({ type: 'agent', request: ++this.agentSequence,
        payload: JSON.stringify({action: 'preview', rle: data.rle}) });
    }, 100);
  }

  private endAgentPreview(): void {
    clearTimeout(this.agentPreviewTimer); this.agentPreviewTimer = -1; this.agentPreviewPending = '';
    this.send({ type: 'agent', request: ++this.agentSequence, payload: '{"action":"preview_end"}' });
  }

  private showAgentTemplate(name: string): void {
    if (!this.agent.busy) return;
    clearTimeout(this.agentPreviewTimer); this.agentPreviewTimer = -1; this.agentPreviewPending = '';
    this.send({ type: 'agent', request: ++this.agentSequence,
      payload: JSON.stringify({action: 'preview_template', name: name}) });
  }

  private async agentTool(name: string, args: AgentArgs): Promise<string> {
    if (!this.agent.busy) return '{"ok":false,"error":"cancelled"}';
    const run = this.agentVisualRun;
    if (name.startsWith('canvas_') || name === 'template_place') {
      this.endAgentPreview(); this.research.hide();
    }
    return this.runAgentTool(name, args, run);
  }

  private async runAgentTool(name: string, args: AgentArgs, run: number): Promise<string> {
    if (!this.agentConsent || !this.privacyAgreed || !this.agent.busy) return '{"ok":false}';
    if (name === 'pattern_search') {
      const query = (args.query ?? '').toLowerCase();
      const matches = this.loadBuiltins().filter((p: BuiltinPattern) => !query.length || `${p.name} ${p.category} ${p.speed ?? ''}`.toLowerCase().includes(query));
      const offset = Math.max(0, Math.floor(args.offset ?? 0));
      return JSON.stringify({ok: true, source: 'builtin', total: matches.length, offset: offset,
        patterns: matches.slice(offset, offset+50).map((p: BuiltinPattern): AgentPatternMatch => ({name: p.name, category: p.category, width: p.width, height: p.height}))});
    }
    if (name === 'pattern_get' || name === 'pattern_import') {
      const pattern = this.loadBuiltins().find((p: BuiltinPattern) => p.name.toLowerCase() === (args.name ?? '').toLowerCase());
      if (!pattern) return '{"ok":false,"error":"pattern_not_found"}';
      const rle = `x = ${pattern.width}, y = ${pattern.height}, rule = B3/S23\n${pattern.rle}`;
      if (name === 'pattern_import') return this.agentNative({action: 'template_save', name: args.template_name, rle: rle});
      return JSON.stringify({ok: true, source: 'builtin', name: pattern.name, category: pattern.category, rle: rle});
    }
    if (name === 'knowledge_sources') return this.agentRaw('knowledge-sources.json');
    if (name === 'research_fetch') return this.research.fetch(args.url ?? '');
    if (name === 'research_search') return this.research.search(args.query ?? '');
    if (name === 'research_find') return this.research.find(args.query ?? '', args.document ?? '');
    if (name === 'research_read') return this.research.read(args.document ?? '', args.offset ?? 0, args.length ?? 12000);
    if (name === 'research_write') return this.research.write(args.name ?? '', args.content ?? '');
    if (name === 'template_from_document') {
      const content = this.research.content(args.document ?? '');
      if (content === undefined) return '{"ok":false,"error":"unknown_document"}';
      return this.agentNative({ action: 'template_save', name: args.name, rle: content });
    }
    if (name === 'research_script') {
      const raw = await this.research.script(args.code ?? '', args.language ?? 'javascript');
      if (run !== this.agentVisualRun) return '{"ok":false,"error":"cancelled"}';
      const execution = JSON.parse(raw) as ResearchResult;
      if (!execution.ok || !execution.value || typeof execution.value !== 'object' || Array.isArray(execution.value)) return raw;
      const value = execution.value;
      const saves: Object[] = [];
      let ok = true;
      if ((value.templates?.length ?? 0) > 64) return '{"ok":false,"error":"too_many_templates"}';
      for (const template of value.templates ?? []) {
        if (!this.agent.busy || run !== this.agentVisualRun) return '{"ok":false,"error":"cancelled"}';
        const saved = JSON.parse(await this.agentNative({action: 'template_save', name: template.name, rle: template.rle})) as NativeTemplateResult;
        ok = ok && saved.ok; saves.push(saved);
      }
      const summary: Record<string, Object> = {};
      const fields = value as Record<string, Object>;
      for (const key of Object.keys(fields)) if (key !== 'templates') summary[key] = fields[key];
      const response = JSON.stringify({ok: ok, result: value.result ?? summary, template_results: saves, output: execution.output ?? ''});
      return response.length > 48000 ? '{"ok":false,"error":"script_result_too_large"}' : response;
    }
    if (name === 'template_save' || name === 'template_list' || name === 'template_info' || name === 'template_compose' || name === 'template_place') { args.action = name; return this.agentNative(args); }
    if (name === 'canvas_fingerprint') { args.action = name; return this.agentNative(args); }
    if (name === 'canvas_save') { args.action = name; const result = await this.agentNative(args); this.refreshPatterns(); return result; }
    if (name === 'canvas_fit') { args.action = 'fit'; return this.agentNative(args); }
    if (name === 'canvas_summary') { args.action = 'summary'; return this.agentNative(args); }
    if (name === 'canvas_state') return this.agentNative({ action: 'state' });
    if (name === 'canvas_read') args.action = 'read';
    else if (name === 'canvas_edit') args.action = 'edit';
    else if (name !== 'canvas_control') return '{"ok":false,"error":"unknown_tool"}';
    return this.agentNative(args);
  }

  private agentSend(): void {
    if (this.agentStoreScene || this.agentRegionUnavailable || this.agent.busy ||
      this.agentConfigurationBusy || this.agentKeyMutationBusy || !this.agentInput.trim() || !this.agent.systemPrompt) return;
    if (!this.agentKey.trim() || !this.agentConsent || !this.agentModel) return;
    this.agent.key = this.agentKey; this.agent.consent = this.agentConsent;
    if (this.context().applicationInfo.debug && (AppStorage.get<string>('agentSmoke') ?? '').length > 0) this.agentSmokeStarted = true;
    const input = this.agentInput; this.agentInput = '';
    this.agent.send(input);
  }

  private agentDockY(): number {
    const inset = 8 + this.agentRulerInset*this.areaHeight;
    return this.agentDockTop ? this.agentCanvasY*this.areaHeight+inset :
      (this.agentCanvasY+this.agentCanvasHeight)*this.areaHeight-54-inset;
  }
  private agentBarWidth(): number { return Math.max(100, Math.min(540,this.agentCanvasWidth*this.areaWidth-32)); }
  private agentBarX(): number {
    const left = this.agentCanvasX*this.areaWidth;
    const width = this.agentCanvasWidth*this.areaWidth;
    return Math.max(left,Math.min(left+width-this.agentBarWidth(),left+(width-this.agentBarWidth())/2+this.agentDragX));
  }

  private openSupportEmail(): void {
    this.context().startAbility({action: 'ohos.want.action.viewData', uri: 'mailto:support@lazyjazz.net'}).catch(() => {
      this.getUIContext().showAlertDialog({
        title: this.agent.text('应用投诉与反馈', 'App complaints and feedback'),
        message: this.agent.text('未能打开邮件应用，请使用你的邮箱发送至 support@lazyjazz.net。请勿发送 API Key 或其他敏感信息。', 'Could not open email. Use your email service to write to support@lazyjazz.net. Do not send API keys or other sensitive information.'),
        confirm: { value: this.agent.text('知道了', 'OK'), action: () => {} }
      });
    });
  }

  @Builder
  private agentConfigurationStatus() {
    if (this.agentConfigurationBusy || this.agentKeyMutationBusy) {
      Row({ space: 8 }) {
        LoadingProgress().width(18).height(18).color(TINT)
        Text(this.agent.text('正在配置服务…', 'Configuring service…')).fontSize(12).fontColor(SECONDARY)
      }
    }
    if (this.agentConfigurationError.length) {
      Text(this.agentConfigurationError).fontSize(12).fontColor('#FFCC80')
      Button(this.agent.text('重试连接', 'Retry connection'))
        .backgroundColor(Color.Transparent).fontColor(TINT)
        .enabled(!this.agentConfigurationBusy && !this.agentKeyMutationBusy)
        .onClick(() => { this.selectAgentProvider(this.agentProviderIndex, false); })
    }
  }

  @Builder
  private agentKeySheet() {
    Scroll() {
    Column({space:16}) {
      Text(AGENT_PROVIDERS[this.agentProviderIndex].title + (this.agentRegionUnavailable ? '' : ' API Key')).fontSize(20).fontColor(LABEL)
      if (AGENT_PROVIDERS[this.agentProviderIndex].id === 'openai') {
        Text(this.agent.text('中国大陆地区不支持 OpenAI API 服务。请使用 DeepSeek；OpenAI 仅适用于其支持的国家和地区。', 'OpenAI API services are not supported in mainland China. Please use DeepSeek. OpenAI is available only in its supported countries and regions.')).fontSize(14).fontColor(LABEL)
      }
      if (!this.agentRegionUnavailable) {
              TextInput({text: this.agentKeyInput, placeholder: 'API Key'}).type(InputType.Password)
                .onChange((value: string) => { this.agentKeyInput = value; })
              Row({space: 8}) {
                Button(this.agent.text('保存密钥', 'Save key')).backgroundColor(Color.Transparent).fontColor(TINT).enabled(this.agentKeyInput.trim().length > 0 && !this.agentKeyMutationBusy)
                  .onClick(() => { this.saveAgentKey(); })
                Button(this.agent.text('删除密钥', 'Delete key')).backgroundColor(Color.Transparent).fontColor('#FF6961').enabled(this.agentKey.length > 0 && !this.agentKeyMutationBusy)
                  .onClick(() => { this.confirmDeleteAgentKey(); })
                Button(this.agent.text('获取密钥', 'Get a key')).backgroundColor(Color.Transparent).fontColor(TINT).onClick(() => {
                  this.context().startAbility({action: 'ohos.want.action.viewData', uri: AGENT_PROVIDERS[this.agentProviderIndex].keyURL}).catch(() => {
                    this.agentConfigurationError = this.agent.text('无法打开浏览器', 'Could not open the browser');
                  });
                })
              }

      Row({space:8}) {
        Checkbox().select(this.agentConsent).onChange((value:boolean) => { this.setAgentConsent(value); })
        Text(this.agent.text('允许将消息与必要画布数据发送给 ', 'Allow messages and necessary canvas data to be sent to ')+AGENT_PROVIDERS[this.agentProviderIndex].title)
          .fontSize(13).fontColor(SECONDARY).layoutWeight(1)
      }
      Text(this.agent.text('密钥仅保存在此设备的安全存储中。API 使用费用由你的账户承担。', 'Your key stays in secure storage on this device. API usage is billed to your account.')).fontSize(12).fontColor(SECONDARY)
      this.agentConfigurationStatus()
      }
      Text(this.agent.text('应用投诉与反馈', 'App complaints and feedback')).fontSize(16).fontColor(LABEL)
      Button(this.agent.text('联系开发者', 'Contact the developer')).backgroundColor(Color.Transparent).fontColor(TINT)
        .onClick(() => this.openSupportEmail())
      Text('support@lazyjazz.net').fontSize(13).fontColor(SECONDARY).copyOption(CopyOptions.LocalDevice)
      Text(this.agent.text('受理应用功能、隐私及 AI 使用中的投诉举报，核查应用侧问题；模型内容或 API 服务问题可同时联系服务商。请说明问题、发生时间和应用版本，可自愿提供脱敏截图。请勿发送 API Key 或其他敏感信息；不会自动附带对话或存档。', 'Report app, privacy or AI-related concerns to the developer for review of app-side issues. You may also contact the provider about model content or API services. Describe the issue, when it occurred and your app version; redacted screenshots are optional. Do not send API keys or other sensitive information. Conversations and saves are not attached automatically.')).fontSize(12).fontColor(SECONDARY)
      if (AGENT_PROVIDERS[this.agentProviderIndex].id === 'deepseek') {
        Text(this.agent.text('DeepSeek 内容投诉与反馈', 'DeepSeek content complaints and feedback')).fontSize(16).fontColor(LABEL)
        Button(this.agent.text('邮件投诉与反馈', 'Report by email')).backgroundColor(Color.Transparent).fontColor(TINT)
          .onClick(() => {
            this.context().startAbility({action: 'ohos.want.action.viewData', uri: 'mailto:api-service@deepseek.com'}).catch(() => {
              this.agentConfigurationError = this.agent.text('无法打开邮件应用，请复制下方邮箱或使用开放平台“联系我们”。', 'Could not open email. Copy the address below or use Contact us on the open platform.');
            });
          })
        Text('api-service@deepseek.com').fontSize(13).fontColor(SECONDARY).copyOption(CopyOptions.LocalDevice)
        Button(this.agent.text('开放平台 · 联系我们', 'Open platform · Contact us')).backgroundColor(Color.Transparent).fontColor(TINT)
          .onClick(() => {
            this.context().startAbility({action: 'ohos.want.action.viewData', uri: 'https://platform.deepseek.com/'}).catch(() => {
              this.agentConfigurationError = this.agent.text('无法打开浏览器', 'Could not open the browser');
            });
          })
        Text(this.agent.text('登录开放平台后选择“联系我们”。模型生成内容及 API 服务问题请联系 DeepSeek；应用界面、存储和工具执行问题由本应用开发者处理。不会自动发送密钥或会话内容。', 'Sign in to the open platform and choose Contact us. Contact DeepSeek about model output and API services; the app developer handles interface, storage and tool execution issues. No keys or conversation content are sent automatically.')).fontSize(12).fontColor(SECONDARY)
      }
      Button(this.agent.text('完成', 'Done')).onClick(() => { this.agentKeyInput='';this.agentSettings=false; })
    }.padding(24).width('100%')
    }.width('100%').height('100%').scrollBar(BarState.Auto)
  }

  private agentTranscriptHeight(): number {
    const consentHeight = !this.agentConsent && this.agentKey.length > 0 ? 50 : 0;
    const errorHeight = this.agentConfigurationError.length > 0 ? 110 : 0;
    const loadingHeight = this.agentConfigurationBusy || this.agentKeyMutationBusy ? 32 : 0;
    const available = Math.min(480, this.areaHeight - this.safeBottom - 20);
    return Math.max(60, Math.min(230, available - 250 - consentHeight - errorHeight - loadingHeight));
  }

  @Builder
  private agentOverlay() {
    Column({ space: 10 }) {
      if (this.agentVisible) {
        Column({ space: 10 }) {
          Row() {
            Button({ type: ButtonType.Normal }) {
              SymbolGlyph($r('sys.symbol.gearshape')).fontSize(20).fontColor([TINT])
            }.width(40).height(40).backgroundColor(Color.Transparent).accessibilityText(this.agent.text('API 密钥设置', 'API key settings'))
              .onClick(() => { this.agentKeyInput = ''; this.agentSettings = !this.agentSettings; })
            Select([{value:'DeepSeek'}, {value:'OpenAI'}]).selected(this.agentProviderIndex)
              .value(AGENT_PROVIDERS[this.agentProviderIndex].title).font({size:14}).width(112)
              .padding({left:4,right:4})
              .backgroundColor(Color.Transparent).fontColor(TINT)
              .onSelect((index: number) => { this.selectAgentProvider(index); })
            if (!this.agentRegionUnavailable) {
            Select(this.agentModels.map((model: string): SelectOption => { return { value: model }; }))
              .value(this.agentModel || this.agent.text('选择模型', 'Select model')).font({size:12}).layoutWeight(1)
              .padding({left:4,right:4})
              .backgroundColor(Color.Transparent).fontColor(TINT)
              .enabled(this.agentModels.length > 0 && !this.agentBusy && !this.agentConfigurationBusy)
              .onSelect((index: number) => { this.agent.resetConversation(); this.agentModel = this.agentModels[index]; this.agent.model = this.agentModel;
                this.agentPreferences().putSync('model.'+AGENT_PROVIDERS[this.agentProviderIndex].id,this.agentModel); this.agentPreferences().flush(); })
            }
            Button({ type: ButtonType.Normal }) {
              SymbolGlyph($r('sys.symbol.chevron_down')).fontSize(18).fontColor([TINT])
            }.width(40).height(40).backgroundColor(Color.Transparent)
              .accessibilityText(this.agent.text('收起', 'Close')).onClick(() => { this.agentVisible = false; })
          }.width('100%')
          Text(this.agent.text('内容由 AI 生成，请核实。', 'Content is generated by AI. Please verify.'))
            .fontSize(13).fontColor(LABEL).width('100%')
          if (this.agentRegionUnavailable) {
            Text(this.agent.text('中国大陆地区不支持 OpenAI API 服务，请使用 DeepSeek。', 'OpenAI API services are not supported in mainland China. Please use DeepSeek.')).fontSize(14).fontColor(LABEL)
          } else {
          if (!this.agentConsent && this.agentKey.length > 0) {
            Row({ space: 8 }) {
              Checkbox().select(this.agentConsent).onChange((value: boolean) => { this.setAgentConsent(value); })
              Text(this.agent.text('允许将消息与必要画布数据发送给 ', 'Allow messages and necessary canvas data to be sent to ') + AGENT_PROVIDERS[this.agentProviderIndex].title)
                .fontSize(12).fontColor(SECONDARY).layoutWeight(1)
            }
          }
          this.agentConfigurationStatus()
          if (!this.agentKey.length && !this.agentStoreScene) {
            Text(this.agent.text('请先提供 API Key 以使用助手。', 'Add your API key to use the assistant.')).fontColor(SECONDARY).padding(20)
            Button(this.agent.text('设置 API Key', 'Set API key')).onClick(() => { this.agentSettings=true; })
          } else {
          Scroll(this.agentScroller) {
            Column({ space: 14 }) {
              if (!this.agentLines.length) { Text(this.agent.text('试试：放置一艘滑翔机，运行四代。', 'Try placing a glider and advancing four generations.')).fontColor(SECONDARY) }
              ForEach(this.agentLines, (line: AgentLine, index: number) => {
                Column({ space: 4 }) {
                  Text(line.role === 'user' ? this.agent.text('我', 'Me') : 'Life Agent (AI)').fontSize(12).fontColor(SECONDARY)
                  Text(line.text).fontSize(16).fontColor(LABEL).copyOption(CopyOptions.InApp)
                    .padding(line.role === 'user' ? 12 : 0)
                    .backgroundColor(line.role === 'user' ? '#334A90D9' : Color.Transparent).borderRadius(16)
                }.width('100%').alignItems(line.role === 'user' ? HorizontalAlign.End : HorizontalAlign.Start)
              }, (line: AgentLine, index: number) => `${index}`)
              if (this.agentLive.length > 0) { Text(this.agentLive).fontSize(16).fontColor(LABEL).width('100%') }
            }.width('100%').alignItems(HorizontalAlign.Start)
          }.height(this.agentTranscriptHeight()).width('100%')
            .onAppear(() => { setTimeout((): void => { this.agentScroller.scrollEdge(Edge.Bottom); }, 0); })
          }
          Row({ space: 8 }) {
            TextInput({ placeholder: this.agent.text('描述你想探索的结构…', 'Describe your idea…'), text: this.agentInput })
              .id('agent-message-input').enabled(this.agentKey.length > 0).layoutWeight(1).onChange((value: string) => { this.agentInput = value; }).onSubmit(() => this.agentSend())
            if (this.agentBusy) { Button(this.agent.text('停止', 'Stop')).onClick(() => this.agent.cancel()) }
            else { Button(this.agent.text('发送', 'Send')).enabled(this.agentConsent && this.agentKey.trim().length > 0 && this.agentModel.length > 0 && this.agentInput.trim().length > 0).onClick(() => this.agentSend()) }
          }
          }
        }.padding(16).width('100%').borderRadius(24).backgroundColor('#D91C1C1E').backdropBlur(24)
      } else {
        Row({ space: 8 }) {
          if (this.agentBusy) { LoadingProgress().width(18).height(18).color('#9BD7FF') }
          Text(this.agentBusy ? this.agentProgress : this.agentOutcome || this.agent.text('让 Agent 帮你探索…', 'Explore with Agent…'))
            .fontSize(14).fontColor(this.agentBusy ? '#C6E8FF' : LABEL).maxLines(2).layoutWeight(1)
            .onClick(() => { this.agentVisible = true; if (!this.agentKey.length) this.agentSettings=true; })
          if (this.agentBusy) {
            Button(this.agent.text('停止', 'Stop')).fontSize(14).backgroundColor('#345C78').onClick(() => this.agent.cancel())
          } else {
            Button({ type: ButtonType.Normal }) {
              SymbolGlyph($r('sys.symbol.message_on_message')).fontSize(20).fontColor([LABEL])
            }.width(40).height(40).backgroundColor(Color.Transparent)
              .accessibilityText(this.agentOutcome.length ? this.agent.text('查看', 'View') : this.agent.text('输入', 'Write'))
              .onClick(() => { this.agentVisible = true; if (!this.agentKey.length) this.agentSettings=true; })
          }
        }.padding({ left: 16, right: 8 }).height(54).borderRadius(27)
          .backgroundColor(this.agentBusy ? '#EE193044' : '#D92C2C2E').backdropBlur(24)
          .gesture(PanGesture({distance: 8})
            .onActionUpdate((event: GestureEvent) => { this.agentDragX = event.offsetX; this.agentDragY = event.offsetY; })
            .onActionEnd((event: GestureEvent) => {
              const top = this.agentDockY()+27+event.offsetY < (this.agentCanvasY+this.agentCanvasHeight/2)*this.areaHeight;
              animateTo({duration: 250, curve: Curve.EaseOut}, () => {
                this.agentDockTop = top;
                this.agentPreferences().putSync('dockTop',top); this.agentPreferences().flush();
                this.agentDragX = 0; this.agentDragY = 0;
              });
            }).onActionCancel(() => { this.agentDragX = 0; this.agentDragY = 0; }))
      }
    }.width(this.agentVisible ? Math.min(this.areaWidth*0.92,560) : this.agentBarWidth())
      .position({ x: this.agentVisible ? (this.areaWidth-Math.min(this.areaWidth*0.92,560))/2 : this.agentBarX(),
        y: this.agentVisible ? Math.max(20, this.areaHeight-480-this.safeBottom) :
          Math.max(this.agentCanvasY*this.areaHeight,Math.min((this.agentCanvasY+this.agentCanvasHeight)*this.areaHeight-54,this.agentDockY()+this.agentDragY)) })
      .bindSheet($$this.agentSettings, this.agentKeySheet(), {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE], dragBar: true, backgroundColor: SHEET,
        scrollSizeMode: ScrollSizeMode.CONTINUOUS,
        onDisappear: () => { this.agentKeyInput=''; }
      })
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      // The canvas fills the display; the page stays blank until resources are ready.
      if (this.privacyAgreed && this.opened) {
        Stack() { this.surface() }
          .width('100%').height('100%')
          .onAreaChange((oldArea: Area, area: Area) => this.canvasArea(area))
      }
      Web({ src: $rawfile('research.html'), controller: this.research.controller })
        .javaScriptAccess(true).domStorageAccess(false).fileAccess(false)
        .javaScriptProxy({ object: this.research.bridge, name: 'researchBridge', methodList: ['finish', 'preview'], controller: this.research.controller })
        .onPageEnd(() => { this.research.ready = true; })
        .width(1).height(1).opacity(0).hitTestBehavior(HitTestMode.None)
      if (this.privacyAgreed && this.opened) { this.agentOverlay() }
      if (!this.privacyAgreed && this.privacyError.length > 0) {
        Column({ space: 20 }) {
          Text($r('app.string.privacy_title')).fontSize(22).fontColor(LABEL)
          Text(this.privacyError).fontSize(16).fontColor(SECONDARY)
          Button($r('app.string.privacy_retry')).enabled(!this.privacyBusy)
            .onClick(() => this.requestPrivacy())
          Button($r('app.string.privacy_exit')).onClick(() => {
            this.context().terminateSelf().catch(() => { this.privacyError = this.text('privacy_exit_failed'); });
          })
        }.padding(32).width('100%').height('100%').justifyContent(FlexAlign.Center)
      }
    }
    .width('100%').height('100%').backgroundColor(BACKGROUND)
    .onAreaChange((oldArea: Area, area: Area) => {
      this.rootWidth = Number(area.width);
    })
    .bindSheet($$this.libraryVisible, this.patternLibrary(), {
      detents: [SheetSize.MEDIUM, SheetSize.LARGE], dragBar: true, backgroundColor: SHEET,
      title: { title: this.librarySave ? $r('app.string.save_pattern') : $r('app.string.open_pattern') },
      onDisappear: () => this.libraryDismissed()
    })
  }
}
