/**
 * NPU Gewu LLM integration via NAPI → OH_QoS_Gewu* → NPU.
 */

import common from '@ohos.app.ability.common';
import gewullm from 'libgewullm.so';

export class GewuRequest {
  modelType: string;
  modelId: string;
  device: string;
  imagePath: string;
  systemPrompt: string;
  user1Prompt: string;
  user2Prompt: string;

  constructor(modelType: string, modelId: string, device: string, imagePath: string,
    systemPrompt: string, user1Prompt: string, user2Prompt: string) {
    this.modelType = modelType;
    this.modelId = modelId;
    this.device = device;
    this.imagePath = imagePath;
    this.systemPrompt = systemPrompt;
    this.user1Prompt = user1Prompt;
    this.user2Prompt = user2Prompt;
  }
}

export class GewuResult {
  code: number;
  content: string;
  reason: string;

  constructor(code: number, content: string, reason: string) {
    this.code = code;
    this.content = content;
    this.reason = reason;
  }
}

class GewuImageUrl {
  url: string;
  constructor(url: string) { this.url = url; }
}

class GewuTextPart {
  type: string;
  text: string;
  constructor(text: string) { this.type = 'text'; this.text = text; }
}

class GewuImagePart {
  type: string;
  image_url: GewuImageUrl;
  constructor(imageUrl: GewuImageUrl) { this.type = 'image_url'; this.image_url = imageUrl; }
}

class GewuSystemMessage {
  role: string;
  content: string;
  constructor(content: string) { this.role = 'system'; this.content = content; }
}

class GewuUserMessage {
  role: string;
  content: Object[];
  constructor(parts: Object[]) { this.role = 'user'; this.content = parts; }
}

class GewuRequestJson {
  type: string;
  device: string;
  stream: boolean;
  messages: Object[];

  constructor(type: string, device: string, stream: boolean, messages: Object[]) {
    this.type = type;
    this.device = device;
    this.stream = stream;
    this.messages = messages;
  }
}

export class GewuLLM {
  private initialized: boolean = false;

  constructor(context: common.UIAbilityContext) {
    // context reserved for future use (e.g. cacheDir for temp images)
  }

  async init(modelId: string, device: string): Promise<void> {
    const result: string = await gewullm.gewuInit(modelId, device);
    if (result.length === 0) {
      throw new Error('Gewu session 创建失败');
    }
    this.initialized = true;
  }

  async ask(req: GewuRequest): Promise<GewuResult> {
    if (!this.initialized) {
      throw new Error('Gewu session 未初始化');
    }
    // Ensure session is created with this modelId
    await this.init(req.modelId, req.device);

    // Build typed request JSON
    const userParts: Object[] = [];
    userParts.push(new GewuTextPart(req.user1Prompt));
    userParts.push(new GewuImagePart(new GewuImageUrl(req.imagePath)));
    userParts.push(new GewuTextPart(req.user2Prompt));

    const msgs: Object[] = [];
    msgs.push(new GewuSystemMessage(req.systemPrompt));
    msgs.push(new GewuUserMessage(userParts));

    const body: GewuRequestJson = new GewuRequestJson(
      req.modelType, req.device, true, msgs
    );

    const inputJson: string = JSON.stringify(body);
    const raw: string = await gewullm.gewuAsk(inputJson);
    const parsed: Object = JSON.parse(raw) as Object;
    const data: Record<string, Object> = parsed as Record<string, Object>;
    const code: number = Number(data['code']);
    const content: string = (data['content'] as string) ?? '';
    const reason: string = (data['reason'] as string) ?? '';
    const result: GewuResult = new GewuResult(code, content, reason);
    if (result.code !== 0) {
      throw new Error(result.reason.length > 0 ? result.reason : 'Gewu 推理失败');
    }
    return result;
  }

  async destroy(): Promise<void> {
    await gewullm.gewuDestroy();
    this.initialized = false;
  }
}