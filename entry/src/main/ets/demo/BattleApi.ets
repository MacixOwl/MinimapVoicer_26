/**
 * Battle analysis API supporting both PIM (local) and Cloud modes.
 *
 * Uses the HoK locate pipeline:
 *   1. Send resized minimap (768x768) to the LLM
 *   2. Parse structured JSON coordinates from the response
 *   3. Scale coordinates to 320x288 pixel space
 *   4. Run through PASS pipeline -> Chinese battle status message
 *
 * Mode differences:
 *   - PIM:  coordinates 0-1000 normalised, no API key required
 *   - Cloud: coordinates in 768x768 image pixels, API key required
 */

import http from '@ohos.net.http';
import { CloudImage } from './CloudImages';
import { LOCATE_SYSTEM_PROMPT, LOCATE_USER1_PROMPT, LOCATE_USER2_PROMPT } from './GamePrompt';
import { handleJson, getPassName, LLMOutput } from './PASSPipeline';
import { MapQuery, MAP_W, MAP_H } from './MapQuery';
import { CLOUD_FRAME_MAX_AGE_MS, LIVE_FRAME_MAX_AGE_MS, CloudFrameExpiredError, BattleLlmError,
  assertCloudFrameFresh, liveRequestBudgetMs } from './CloudTiming';
import { GewuLLM, GewuRequest, GewuResult } from './GewuLLM';

// ── config ───────────────────────────────────────────────────────────────

export type BattleMode = string; // 'pim' | 'cloud'

export class BattleConfig {
  mode: BattleMode;
  endpoint: string;
  model: string;
  apiKey: string;

  constructor(mode: BattleMode, endpoint: string, model: string, apiKey: string) {
    this.mode = mode;
    this.endpoint = endpoint;
    this.model = model;
    this.apiKey = apiKey;
  }
}

// Target image size matching HoK locate pipeline
export const TARGET_SIZE = 768;
// PIM normalises coords to [0, 1000)
const PIM_COORD_SPACE = 1000;

// ── request/response types ───────────────────────────────────────────────

class ContentPart {
  type: string;
  text?: string;
  image_url?: ContentImageUrl;

  constructor(type: string) {
    this.type = type;
  }
}

class ContentImageUrl {
  url: string;
  constructor(url: string) {
    this.url = url;
  }
}

class ChatMessage {
  role: string;
  content: Object; // string | ContentPart[]

  constructor(role: string, content: Object) {
    this.role = role;
    this.content = content;
  }
}

class ExtraBody {
}

class ChatRequest {
  model: string;
  messages: ChatMessage[];
  temperature: number;
  top_k: number;
  stream: boolean;
  extra_body: Object;

  constructor() {
    this.model = '';
    this.messages = [];
    this.temperature = 0;
    this.top_k = 1;
    this.stream = false;
    this.extra_body = new ExtraBody();
  }
}

class ResponseMessage {
  content?: string;
}

class ChatChoice {
  finish_reason?: string;
  message?: ResponseMessage;
}

class TokenUsage {
  prompt_tokens?: number;
  completion_tokens?: number;
  total_tokens?: number;
}

class ChatReply {
  choices?: ChatChoice[];
  usage?: TokenUsage;
}

export class BattleResult {
  text: string;
  passName: string;
  latencyMs: number;
  llmOutput: LLMOutput;
  promptTokens: number;
  completionTokens: number;
  totalTokens: number;

  constructor(text: string, passName: string, latencyMs: number,
    llmOutput: LLMOutput, promptTokens: number, completionTokens: number, totalTokens: number) {
    this.text = text;
    this.passName = passName;
    this.latencyMs = latencyMs;
    this.llmOutput = llmOutput;
    this.promptTokens = promptTokens;
    this.completionTokens = completionTokens;
    this.totalTokens = totalTokens;
  }
}

export class BattleStats {
  requests: number;
  inputTokens: number;
  outputTokens: number;
  usageResponses: number;
  lastLatencyMs: number;

  constructor() {
    this.requests = 0;
    this.inputTokens = 0;
    this.outputTokens = 0;
    this.usageResponses = 0;
    this.lastLatencyMs = 0;
  }
}

// ── helpers ──────────────────────────────────────────────────────────────

export function battleChatUrl(endpoint: string): string {
  const value = endpoint.trim().replace(/\/+$/, '');
  if (value.endsWith('/chat/completions')) return value;
  return value + (/\/v\d+$/.test(value) ? '' : '/v1') + '/chat/completions';
}

export function validateBattleConfig(config: BattleConfig): void {
  battleChatUrl(config.endpoint);
  if (!config.model.trim() || config.model.trim().length > 128 || /\s/.test(config.model.trim())) {
    throw new Error('请填写有效的模型ID');
  }
  if (config.mode === 'cloud' || config.mode === 'cloud-tiny') {
    if (!config.apiKey || !config.apiKey.trim() || /\s/.test(config.apiKey.trim())) {
      throw new Error('云端模式需要填写API Key');
    }
  }
  if (config.mode !== 'pim' && config.mode !== 'cloud' && config.mode !== 'cloud-tiny' && config.mode !== 'npu') {
    throw new Error('模式须为 pim、cloud、cloud-tiny 或 npu');
  }
}

// ── coordinate scaling ───────────────────────────────────────────────────

function scaleCoords(rawList: Object[], coordSpace: number, mapW: number, mapH: number): number[][] {
  const result: number[][] = [];
  for (let i = 0; i < rawList.length; i++) {
    const item: Object = rawList[i];
    if (Array.isArray(item)) {
      const arr: Object[] = item as Object[];
      if (arr.length >= 2) {
        const x: number = Math.floor(Number(arr[0]) * mapW / coordSpace);
        const y: number = Math.floor(Number(arr[1]) * mapH / coordSpace);
        result.push([x, y]);
      }
    }
  }
  return result;
}

// ── API class ────────────────────────────────────────────────────────────

export class BattleApi {
  private pending: http.HttpRequest | undefined;
  private generation: number = 0;
  private mapQuery: MapQuery | undefined;
  private gewu: GewuLLM | undefined;
  private _requests: number = 0;
  private _inputTokens: number = 0;
  private _outputTokens: number = 0;
  private _usageResponses: number = 0;
  private _lastLatencyMs: number = 0;

  setMapQuery(mq: MapQuery): void {
    this.mapQuery = mq;
  }

  setGewu(gewu: GewuLLM): void {
    this.gewu = gewu;
  }

  resetStats(): void {
    this._requests = 0;
    this._inputTokens = 0;
    this._outputTokens = 0;
    this._usageResponses = 0;
    this._lastLatencyMs = 0;
  }

  stats(): BattleStats {
    const s = new BattleStats();
    s.requests = this._requests;
    s.inputTokens = this._inputTokens;
    s.outputTokens = this._outputTokens;
    s.usageResponses = this._usageResponses;
    s.lastLatencyMs = this._lastLatencyMs;
    return s;
  }

  cancel(): void {
    ++this.generation;
    if (this.pending) {
      this.pending.destroy();
      this.pending = undefined;
    }
  }

  /**
   * Analyze a minimap image through the locate pipeline.
   */
  async analyze(config: BattleConfig, current: CloudImage, live: boolean): Promise<BattleResult> {
    validateBattleConfig(config);
    if (!this.mapQuery) {
      throw new Error('MapQuery 未初始化');
    }

    const maxAgeMs: number = live ? LIVE_FRAME_MAX_AGE_MS : CLOUD_FRAME_MAX_AGE_MS;
    assertCloudFrameFresh(current.capturedAt, maxAgeMs);
    if (current.issue) {
      throw new Error(current.issue);
    }
    if (this.pending) {
      throw new Error('上一条请求尚未完成');
    }

    const isPIM: boolean = config.mode === 'pim';
    const generation: number = this.generation;

    // Build HoK locate payload
    const contentArr: ContentPart[] = [];
    const part1 = new ContentPart('text');
    part1.text = LOCATE_USER1_PROMPT;
    contentArr.push(part1);

    const part2 = new ContentPart('image_url');
    part2.image_url = new ContentImageUrl(current.url);
    contentArr.push(part2);

    const part3 = new ContentPart('text');
    part3.text = LOCATE_USER2_PROMPT;
    contentArr.push(part3);

    const body: ChatRequest = new ChatRequest();
    body.model = config.model.trim();
    body.temperature = 0;
    body.top_k = 1;
    body.stream = false;
    body.extra_body = new ExtraBody();

    const sysMsg: ChatMessage = new ChatMessage('system', LOCATE_SYSTEM_PROMPT);
    const userMsg: ChatMessage = new ChatMessage('user', contentArr);
    body.messages = [sysMsg, userMsg];

    const budgetMs: number = live ? liveRequestBudgetMs(current.capturedAt) : 90000;
    const request: http.HttpRequest = http.createHttp();
    this.pending = request;
    const startedAt: number = Date.now();
    ++this._requests;
    let deadline: number = -1;

    try {
      let response: http.HttpResponse;
      try {
        const headers: Record<string, string> = { 'Content-Type': 'application/json' };
        if (!isPIM && config.apiKey.length > 0) {
          headers['Authorization'] = `Bearer ${config.apiKey.trim()}`;
        }

        const pending = request.request(battleChatUrl(config.endpoint), {
          method: http.RequestMethod.POST,
          header: headers,
          extraData: JSON.stringify(body),
          connectTimeout: 90000,
          readTimeout: budgetMs,
          expectDataType: http.HttpDataType.STRING,
        });

        if (live) {
          response = await Promise.race<http.HttpResponse>([pending,
            new Promise<http.HttpResponse>((_resolve, reject) => {
              deadline = setTimeout(() => {
                reject(new CloudFrameExpiredError('云端回复超过实时预算，已跳过旧画面'));
                request.destroy();
              }, budgetMs);
            })]);
        } else {
          response = await pending;
        }
      } catch (error) {
        if (error instanceof CloudFrameExpiredError) throw error;
        if (generation !== this.generation) throw new Error('请求已取消');
        if (live && Date.now() - startedAt >= budgetMs - 100) {
          throw new CloudFrameExpiredError('云端回复超过实时预算，跳过旧画面');
        }
        throw new Error('连接失败或超时，请检查网络和接口地址');
      }

      if (generation !== this.generation) throw new Error('请求已取消');

      if (response.responseCode !== 200) {
        const hint401: string = isPIM ? 'PIM服务未要求认证，检查服务配置' : '检查API Key';
        const hints: string[] = [
          '检查模型是否支持图像输入及接口格式',
          hint401,
          '检查模型权限或额度',
          '检查接口地址与模型ID',
          '请求限流或额度不足，请稍后再试',
        ];
        const code: number = response.responseCode;
        const index: number = Math.max(0, code - 400);
        const hint: string = index < hints.length ? hints[index] : '服务暂不可用';
        throw new Error(`HTTP ${code}：${hint}`);
      }

      if (typeof response.result !== 'string' || response.result.length > 262144) {
        throw new Error('响应格式错误或过大');
      }

      let result: ChatReply;
      try {
        result = JSON.parse(response.result) as ChatReply;
      } catch (_e) {
        throw new BattleLlmError('未返回有效JSON');
      }

      // Track token usage
      const usage: TokenUsage | undefined = result.usage;
      const promptTokens: number = (usage && typeof usage.prompt_tokens === 'number' && usage.prompt_tokens >= 0) ? usage.prompt_tokens : 0;
      const completionTokens: number = (usage && typeof usage.completion_tokens === 'number' && usage.completion_tokens >= 0) ? usage.completion_tokens : 0;
      const totalTokens: number = (usage && typeof usage.total_tokens === 'number' && usage.total_tokens >= 0) ? usage.total_tokens : 0;

      if (promptTokens > 0 || completionTokens > 0) {
        this._inputTokens += promptTokens;
        this._outputTokens += completionTokens;
        ++this._usageResponses;
      }

      const choice: ChatChoice | undefined = (result.choices && result.choices.length > 0) ? result.choices[0] : undefined;
      if (choice && choice.finish_reason === 'length') {
        throw new BattleLlmError('回复被截断，跳过播报');
      }

      const llmText: string = (choice && choice.message && choice.message.content) ? choice.message.content : '';
      if (!llmText.trim()) {
        throw new BattleLlmError('模型未返回有效内容');
      }

      // Step 1: Parse LLM JSON coordinates
      let llmJson: Object;
      try {
        let raw: string = llmText.trim();
        if (raw.startsWith('```')) {
          raw = raw.replace(/^`+/, '');
          if (raw.startsWith('json\n')) raw = raw.substring(5);
          if (raw.endsWith('```')) raw = raw.substring(0, raw.length - 3);
          raw = raw.trim();
        }
        llmJson = JSON.parse(raw) as Object;
      } catch (_e) {
        throw new BattleLlmError('模型未返回有效JSON坐标');
      }

      // Step 2: Scale coordinates to 320x288 pixel space
      const isLocalCoord: boolean = isPIM || config.mode === 'cloud-tiny';
      const coordSpace: number = isLocalCoord ? PIM_COORD_SPACE : TARGET_SIZE;
      const jsonObj: Record<string, Object> = llmJson as Record<string, Object>;

      const rawEnemies: Object[] = (Array.isArray(jsonObj['enemyLocations'])) ? jsonObj['enemyLocations'] as Object[] : [];
      const rawAllies: Object[] = (Array.isArray(jsonObj['allyLocations'])) ? jsonObj['allyLocations'] as Object[] : [];
      const rawTurrets: Object[] = (Array.isArray(jsonObj['UnderAttackLocations'])) ? jsonObj['UnderAttackLocations'] as Object[] : [];

      const pxEnemies: number[][] = scaleCoords(rawEnemies, coordSpace, MAP_W, MAP_H);
      const pxAllies: number[][] = scaleCoords(rawAllies, coordSpace, MAP_W, MAP_H);
      const pxTurrets: number[][] = scaleCoords(rawTurrets, coordSpace, MAP_W, MAP_H);

      const llmOutput: LLMOutput = {
        enemyLocations: pxEnemies,
        allyLocations: pxAllies,
        UnderAttackLocations: pxTurrets,
      };

      // Step 3: Run PASS pipeline
      const passJson: string = JSON.stringify({
        enemyLocations: pxEnemies,
        allyLocations: pxAllies,
        UnderAttackLocations: pxTurrets,
      });
      const passResult: string = handleJson(passJson, this.mapQuery);
      const passName: string = getPassName(passResult);

      assertCloudFrameFresh(current.capturedAt, maxAgeMs);

      const latencyMs: number = Math.max(0, Date.now() - startedAt);
      this._lastLatencyMs = latencyMs;

      return new BattleResult(passResult, passName, latencyMs, llmOutput,
        promptTokens, completionTokens, totalTokens);

    } finally {
      clearTimeout(deadline);
      this._lastLatencyMs = Math.max(0, Date.now() - startedAt);
      request.destroy();
      if (this.pending === request) {
        this.pending = undefined;
      }
    }
  }

  /** NPU Gewu mode: local inference via OH_QoS_Gewu API. */
  async analyzeNpu(imagePath: string, capturedAt: number, live: boolean,
    modelType: string, modelId: string, device: string): Promise<BattleResult> {
    if (!this.mapQuery) throw new Error('MapQuery 未初始化');
    if (!this.gewu) throw new Error('Gewu 未初始化');

    const startedAt: number = Date.now();
    ++this._requests;

    let result: GewuResult;
    try {
      result = await this.gewu.ask(
        new GewuRequest(modelType, modelId, device, imagePath, LOCATE_SYSTEM_PROMPT, LOCATE_USER1_PROMPT, LOCATE_USER2_PROMPT)
      );
    } catch (error) {
      throw new BattleLlmError(`Gewu 请求失败，跳过本帧：${(error as Error).message}`);
    }

    const llmText: string = result.content ?? '';
    if (!llmText.trim()) throw new BattleLlmError('Gewu 未返回有效内容');

    // Parse LLM JSON coordinates
    let llmJson: Object;
    try {
      let raw: string = llmText.trim();
      if (raw.startsWith('```')) {
        raw = raw.replace(/^`+/, '');
        if (raw.startsWith('json\n')) raw = raw.substring(5);
        if (raw.endsWith('```')) raw = raw.substring(0, raw.length - 3);
        raw = raw.trim();
      }
      llmJson = JSON.parse(raw) as Object;
    } catch (_e) {
      throw new BattleLlmError('Gewu 未返回有效JSON坐标');
    }

    // Scale coordinates: NPU uses 0-1000 space (same as PIM)
    const jsonObj: Record<string, Object> = llmJson as Record<string, Object>;
    const rawEnemies: Object[] = (Array.isArray(jsonObj['enemyLocations'])) ? jsonObj['enemyLocations'] as Object[] : [];
    const rawAllies: Object[] = (Array.isArray(jsonObj['allyLocations'])) ? jsonObj['allyLocations'] as Object[] : [];
    const rawTurrets: Object[] = (Array.isArray(jsonObj['UnderAttackLocations'])) ? jsonObj['UnderAttackLocations'] as Object[] : [];

    const pxEnemies: number[][] = scaleCoords(rawEnemies, PIM_COORD_SPACE, MAP_W, MAP_H);
    const pxAllies: number[][] = scaleCoords(rawAllies, PIM_COORD_SPACE, MAP_W, MAP_H);
    const pxTurrets: number[][] = scaleCoords(rawTurrets, PIM_COORD_SPACE, MAP_W, MAP_H);

    const llmOutput: LLMOutput = {
      enemyLocations: pxEnemies,
      allyLocations: pxAllies,
      UnderAttackLocations: pxTurrets,
    };

    const passJson: string = JSON.stringify({
      enemyLocations: pxEnemies,
      allyLocations: pxAllies,
      UnderAttackLocations: pxTurrets,
    });
    const passResult: string = handleJson(passJson, this.mapQuery);
    const passName: string = getPassName(passResult);

    const latencyMs: number = Math.max(0, Date.now() - startedAt);
    this._lastLatencyMs = latencyMs;

    return new BattleResult(passResult, passName, latencyMs, llmOutput, 0, 0, 0);
  }
}