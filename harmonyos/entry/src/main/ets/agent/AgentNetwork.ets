import { http } from '@kit.NetworkKit';

export class AgentNetworkState {
  static openAIUnavailable: boolean = false;
}

interface NetworkError { code?: number; message?: string; }

export function isAgentNetworkError(error: Error): boolean {
  const code = (error as NetworkError).code ?? 0;
  // HTTP authentication, quota and server responses are not connectivity failures.
  if (/^HTTP \d+/.test(error.message)) return false;
  return code >= 2300000 && code < 2400000 ||
    /timeout|network|connection|resolve|ssl|incomplete_stream/i.test(error.message);
}

export function traceCountry(trace: string): string {
  const countries = trace.split('\n').filter((line: string) => /^loc=[A-Z]{2}$/.test(line.trim()));
  return countries.length === 1 ? countries[0].trim().slice(4) : '';
}

// No credentials, conversation, or IP query parameter are sent. The service sees
// the connecting IP; only its country code is read, never persisted or logged.
export async function agentConnectionMessage(provider: string, zh: boolean): Promise<string> {
  let country = '';
  if (provider === 'openai') {
    const probe = http.createHttp();
    try {
      const response = await probe.request('https://www.cloudflare.com/cdn-cgi/trace', {
        method: http.RequestMethod.GET, connectTimeout: 3000, readTimeout: 3000,
        usingCache: false, expectDataType: http.HttpDataType.STRING
      });
      if (response.responseCode === 200 && typeof response.result === 'string') country = traceCountry(response.result);
    } catch (_) { /* Unknown location must remain a generic connection error. */ }
    finally { probe.destroy(); }
  }
  if (provider === 'openai') AgentNetworkState.openAIUnavailable = country === 'CN';
  return country === 'CN'
    ? (zh ? '中国大陆地区无法使用 OpenAI API 服务。' : 'OpenAI API services are not available in mainland China.')
    : (zh ? '网络无法连接，请检查网络后重试。' : 'Unable to connect. Check your network and try again.');
}

// Authentication and provider responses are distinct from network/region failures.
export function agentServiceErrorMessage(message: string, zh: boolean): string {
  if (message === 'HTTP 401') return zh ? '密钥无效或已失效，请在设置中更新密钥后重试。' : 'The key is invalid or expired. Update it in settings and retry.';
  if (message === 'HTTP 403') return zh ? '服务商拒绝访问，请检查账号及模型使用权限。' : 'The provider denied access. Check your account and model permissions.';
  if (message === 'HTTP 429') return zh ? '服务商限制了请求，请检查账户额度或稍后重试。' : 'The provider limited this request. Check your quota or try again later.';
  if (/^HTTP 5\d\d$/.test(message)) return zh ? '服务商暂时不可用，请稍后重试。' : 'The provider is temporarily unavailable. Please try again later.';
  return message;
}
