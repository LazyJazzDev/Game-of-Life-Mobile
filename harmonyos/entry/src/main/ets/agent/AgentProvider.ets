import { isAgentNetworkError, agentConnectionMessage } from './AgentNetwork';
import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';

export class AgentProvider {
  id: string;
  title: string;
  baseURL: string;
  keyURL: string;
  constructor(id: string, title: string, baseURL: string, keyURL: string) {
    this.id = id; this.title = title; this.baseURL = baseURL; this.keyURL = keyURL;
  }
}
export const AGENT_PROVIDERS: AgentProvider[] = [
  new AgentProvider('deepseek', 'DeepSeek', 'https://api.deepseek.com', 'https://platform.deepseek.com/api_keys'),
  new AgentProvider('openai', 'OpenAI', 'https://api.openai.com/v1', 'https://platform.openai.com/api-keys')
];
interface ModelEntry { id: string; }
interface ModelList { data: ModelEntry[]; }

export class AgentKeyStore {
  private static query(provider: AgentProvider): asset.AssetMap {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, new util.TextEncoder().encodeInto('life.agent.' + provider.id));
    return query;
  }
  static async read(provider: AgentProvider): Promise<string> {
    const query = AgentKeyStore.query(provider);
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    try {
      const rows = await asset.query(query);
      if (!rows.length) return '';
      return new util.TextDecoder('utf-8').decodeToString(rows[0].get(asset.Tag.SECRET) as Uint8Array);
    } catch (error) {
      if ((error as ErrorWithCode).code === 24000002) return '';
      throw new Error('Secure credential storage failed');
    }
  }
  static async save(provider: AgentProvider, key: string): Promise<void> {
    const attributes: asset.AssetMap = new Map();
    attributes.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(key.trim()));
    try { await asset.update(AgentKeyStore.query(provider), attributes); }
    catch (error) {
      if ((error as ErrorWithCode).code !== 24000002) throw new Error('Secure credential storage failed');
      const entry = AgentKeyStore.query(provider);
      entry.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(key.trim()));
      entry.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
      await asset.add(entry);
    }
  }
  static async remove(provider: AgentProvider): Promise<void> {
    try { await asset.remove(AgentKeyStore.query(provider)); }
    catch (error) { if ((error as ErrorWithCode).code !== 24000002) throw new Error('Secure credential storage failed'); }
  }
}
interface ErrorWithCode { code: number; }
export async function agentModels(provider: AgentProvider, key: string, zh: boolean = true): Promise<string[]> {
  const request = http.createHttp();
  try {
    const response = await request.request(provider.baseURL + '/models', {
      method: http.RequestMethod.GET, header: { 'Authorization': `Bearer ${key}` },
      connectTimeout: 30000, readTimeout: 30000
    });
    if (response.responseCode !== 200) throw new Error(`HTTP ${response.responseCode}`);
    const list = JSON.parse(response.result as string) as ModelList;
    const ids = list.data.map((entry: ModelEntry) => entry.id);
    return provider.id === 'openai' ? ['gpt-6.2-astra', 'gpt-6.2-sol', 'gpt-5.4-mini'].filter((id: string) => ids.includes(id)) : ids.sort();
  } catch (error) {
    if (isAgentNetworkError(error as Error)) throw new Error(await agentConnectionMessage(provider.id, zh));
    throw error as Error;
  } finally { request.destroy(); }
}
