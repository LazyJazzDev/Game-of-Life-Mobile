import { privacyManager } from '@kit.AppGalleryKit';
import { commonEventManager, BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';

// Huawei owns the consent UI and the versioned record. Never substitute a local flag.
export class HostedPrivacy {
  private subscriber?: commonEventManager.CommonEventSubscriber;
  private disposed: boolean = false;

  private failure(stage: string, error: BusinessError): void {
    // Record only the operation and SDK code, never user data or provider keys.
    hilog.error(0, 'HostedPrivacy', '%{public}s failed code=%{public}d', stage, error.code ?? -1);
  }

  isAgreed(): boolean {
    let stage = 'getAppPrivacyMgmtInfo';
    try {
      const info = privacyManager.getAppPrivacyMgmtInfo();
      if (info.type !== privacyManager.AppPrivacyMgmtType.FULL_MODE) return false;
      stage = 'getAppPrivacyResult';
      const results = privacyManager.getAppPrivacyResult();
      const policies = info.privacyInfo.filter(link =>
        link.type === privacyManager.AppPrivacyLinkType.PRIVACY_STATEMENT_LINK);
      return policies.length > 0 && policies.every(link => results.some(result =>
        result.type === privacyManager.AppPrivacyType.PRIVACY_AGREEMENT &&
        result.id === link.id && result.versionCode === link.versionCode &&
        result.result === privacyManager.AppPrivacyResultType.FULL_MODE_AGREED));
    } catch (error) {
      this.failure(stage, error as BusinessError);
      throw new Error((error as BusinessError).message);
    }
  }

  async observe(changed: () => void): Promise<void> {
    try {
      const subscriber = await commonEventManager.createSubscriber({
        events: ['usual.event.PRIVACY_STATE_CHANGED']
      });
      if (this.disposed) return;
      this.subscriber = subscriber;
      commonEventManager.subscribe(subscriber, (error) => {
        // The broadcast is a wakeup only; query this app's authoritative record again.
        if (!error && !this.disposed) changed();
      });
    } catch (error) {
      this.failure('subscribePrivacyEvent', error as BusinessError);
      throw new Error((error as BusinessError).message);
    }
  }

  async request(context: common.UIAbilityContext): Promise<void> {
    try {
      await privacyManager.requestAppPrivacyConsent(context);
    } catch (error) {
      this.failure('requestAppPrivacyConsent', error as BusinessError);
      throw new Error((error as BusinessError).message);
    }
  }

  async showPolicy(context: common.UIAbilityContext): Promise<void> {
    const policy = privacyManager.getAppPrivacyMgmtInfo().privacyInfo.find(link =>
      link.type === privacyManager.AppPrivacyLinkType.PRIVACY_STATEMENT_LINK);
    if (!policy || !policy.url.startsWith('https://')) throw new Error('Hosted privacy policy unavailable');
    await context.openLink(policy.url);
  }

  revoke(): void { privacyManager.disableService(); }

  dispose(): void {
    this.disposed = true;
    if (this.subscriber) {
      try {
        commonEventManager.unsubscribe(this.subscriber, (error) => {
          if (error) hilog.error(0, 'HostedPrivacy', 'Unable to unsubscribe privacy event');
        });
      } catch (e) { hilog.error(0, 'HostedPrivacy', 'Unable to unsubscribe privacy event'); }
    }
    this.subscriber = undefined;
  }
}
