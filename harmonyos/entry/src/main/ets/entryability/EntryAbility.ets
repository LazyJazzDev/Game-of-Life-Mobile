import { UIAbility, ConfigurationConstant, Want } from '@kit.AbilityKit';
import { window, display } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import native from 'libgameoflife.so';

export default class EntryAbility extends UIAbility {
  private captureLanguage: string = '';
  private mainWindow?: window.Window;
  private observingFold: boolean = false;
  private orientationQueue: Promise<void> = Promise.resolve();
  private foldChanged = (): void => { this.updateOrientation().catch(() => {}); };
  private updateOrientation(): Promise<void> {
    const folded = display.isFoldable();
    const status = folded ? display.getFoldStatus() : display.FoldStatus.FOLD_STATUS_UNKNOWN;
    const expanded = status === display.FoldStatus.FOLD_STATUS_EXPANDED ||
      status === display.FoldStatus.FOLD_STATUS_EXPANDED_WITH_SECOND_EXPANDED ||
      status === display.FoldStatus.FOLD_STATUS_EXPANDED_WITH_SECOND_HALF_FOLDED ||
      status === display.FoldStatus.FOLD_STATUS_FOLDED_WITH_SECOND_EXPANDED ||
      status === display.FoldStatus.FOLD_STATUS_HALF_FOLDED_WITH_SECOND_EXPANDED;
    const rotates = folded ? expanded : deviceInfo.deviceType === 'tablet';
    AppStorage.setOrCreate('portraitLocked', !rotates);
    const win = this.mainWindow;
    this.orientationQueue = this.orientationQueue.catch(() => {}).then(async () => {
      if (win && this.mainWindow === win) {
        await win.setPreferredOrientation(rotates ? window.Orientation.AUTO_ROTATION_RESTRICTED : window.Orientation.PORTRAIT);
      }
    });
    return this.orientationQueue;
  }
  onCreate(want: Want): void {
    // Explicit capture arguments only; ordinary launches never seed a board.
    const agentPrompt = want.parameters?.['agentSmoke'];
    AppStorage.setOrCreate('storeAgentScene', this.context.applicationInfo.debug && want.parameters?.['storeAgentScene'] === 'ai-glider');
    AppStorage.setOrCreate('captureOpenAIRegion', this.context.applicationInfo.debug && want.parameters?.['storeAgentScene'] === 'openai-region');
    AppStorage.setOrCreate('agentSmoke', this.context.applicationInfo.debug && typeof agentPrompt === 'string' ? agentPrompt : '');
    const researchTest = want.parameters?.['researchSelftest'];
    AppStorage.setOrCreate('researchSelftest', this.context.applicationInfo.debug && typeof researchTest === 'string' ? researchTest : '');
    AppStorage.setOrCreate('agentForeground', true);
    const pixels = Number(want.parameters?.['captureCellPixels'] ?? 0);
    AppStorage.setOrCreate('captureCellPixels', this.context.applicationInfo.debug &&
      Number.isFinite(pixels) && pixels > 0 && pixels < 128 ? pixels : 0);
    AppStorage.setOrCreate('liveLightning', this.context.applicationInfo.debug && want.parameters?.['liveLightning'] === '1');
    const pattern = want.parameters?.['capturePattern'];
    AppStorage.setOrCreate('captureStepsPerFrame', this.context.applicationInfo.debug ? Number(want.parameters?.['captureStepsPerFrame'] ?? 0) : 0);
    AppStorage.setOrCreate('captureFrames', this.context.applicationInfo.debug ? Number(want.parameters?.['captureFrames'] ?? 0) : 0);
    const zoom = want.parameters?.['captureZoom'];
    const panel = want.parameters?.['capturePanel'];
    const saveName = want.parameters?.['captureSaveName'];
    AppStorage.setOrCreate('capturePattern', typeof pattern === 'string' ? pattern : '');
    AppStorage.setOrCreate('captureZoom', typeof zoom === 'string' ? zoom : '1');
    AppStorage.setOrCreate('capturePanel', typeof panel === 'string' ? panel : '');
    AppStorage.setOrCreate('captureSaveName', typeof saveName === 'string' ? saveName.trim() : '');
    const language = want.parameters?.['captureLanguage'];
    if (typeof language === 'string' && (language === 'en-US' || language === 'zh-CN')) {
      this.captureLanguage = language;
    }
    this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
  }
  onWindowStageCreate(stage: window.WindowStage): void {
    this.configureWindow(stage);
  }
  private async configureWindow(stage: window.WindowStage): Promise<void> {
    try {
      const win = await stage.getMainWindow();
      await win.setWindowLayoutFullScreen(true);
      await win.setWindowSystemBarEnable([]);
      this.mainWindow = win;
      if (display.isFoldable() && !this.observingFold) {
        display.on('foldStatusChange', this.foldChanged);
        this.observingFold = true;
      }
      await this.updateOrientation();
      await stage.loadContent('pages/Index');
      // setLanguage requires an existing window and a loaded page (API 11+).
      if (this.captureLanguage.length > 0) {
        this.context.getApplicationContext().setLanguage(this.captureLanguage);
      }
    } catch (e) {
      AppStorage.setOrCreate('gameStartupError', `Window setup: ${e}`);
    }
  }
  onForeground(): void {
    this.updateOrientation().catch(() => {});
    AppStorage.setOrCreate('agentForeground', true);
    AppStorage.setOrCreate('privacyForeground', Date.now());
    if (AppStorage.get<boolean>('privacyNativeReady')) native.command('{"type":"active","value":true}'); }
  onBackground(): void { AppStorage.setOrCreate('agentForeground', false); if (AppStorage.get<boolean>('privacyNativeReady')) native.background(); }
  onWindowStageDestroy(): void {
    if (this.observingFold) display.off('foldStatusChange', this.foldChanged);
    this.observingFold = false; this.mainWindow = undefined;
    if (AppStorage.get<boolean>('privacyNativeReady')) native.command('{"type":"stop"}'); }
}
