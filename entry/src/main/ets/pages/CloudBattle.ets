import common from '@ohos.app.ability.common';
import preferences from '@ohos.data.preferences';
import notificationManager from '@ohos.notificationManager';
import notification from '@ohos.notification';
import promptAction from '@ohos.promptAction';
import thermal from '@ohos.thermal';
import backgroundTaskManager from '@ohos.resourceschedule.backgroundTaskManager';
import wantAgent from '@ohos.app.ability.wantAgent';
import { CloudPhoneScreen as PhoneScreen } from '../demo/CloudPhoneScreen';
import { VoicePlayer } from '../demo/VoicePlayer';
import { LocalNeuralSpeech } from '../demo/LocalNeuralSpeech';
import { BattleBriefingGate, DEFAULT_SPEECH_RATE, SPEECH_PREVIEW, quietBriefing,
  savedSpeechRate, spokenModeName, spokenLatency } from '../demo/BattleBriefing';
import { parseCaptureIntervalMs } from '../demo/CaptureInterval';
import { parseMinimapRoi } from '../demo/MinimapTracker';
import { DEFAULT_MINIMAP_ROI, LEGACY_MINIMAP_ROI } from '../demo/MinimapCrop';
import { CloudImage, cropCloudMinimap, cropBattleMinimap, selectCloudScreenshot, saveMinimapForNpu } from '../demo/CloudImages';
import { CLOUD_FRAME_MAX_AGE_MS, LIVE_FRAME_MAX_AGE_MS, LIVE_CAPTURE_INTERVAL_MS,
  CloudFrameExpiredError, BattleLlmError, assertCloudFrameFresh } from '../demo/CloudTiming';
import { MapQuery } from '../demo/MapQuery';
import { BattleApi, BattleConfig, BattleMode, BattleResult, validateBattleConfig } from '../demo/BattleApi';
import { GewuLLM } from '../demo/GewuLLM';
import { CaptureFeedback } from '../demo/CaptureFeedback';
import fs from '@ohos.file.fs';

@Entry
@Component
struct CloudBattle {
  // ── PIM mode state ──
  @State private mode: string = 'pim';
  @State private pimEndpoint: string = 'http://169.254.28.79:8080';
  @State private pimModel: string = 'qwen3-vl-4b-w4a16-rknn-768-768-g32';
  // ── Cloud mode state ──
  @State private cloudEndpoint: string = 'https://token-plan.cn-beijing.maas.aliyuncs.com/compatible-mode/v1';
  @State private cloudApiKey: string = '';
  @State private cloudModel: string = 'qwen4-max';
  // ── Cloud-tiny mode state ──
  @State private cloudTinyEndpoint: string = 'https://ws-iwxocarzgsysq8mb.cn-beijing.maas.aliyuncs.com/compatible-mode/v1';
  @State private cloudTinyApiKey: string = '';
  @State private cloudTinyModel: string = 'qwen3.5-27b';
  // ── NPU mode state ──
  @State private npuDevice: string = 'knpu';
  @State private npuModelType: string = 'qwen3vl';
  @State private npuModelId: string = 'qwen3-vl-4b';
  // ── shared state ──
  @State private roi: string = DEFAULT_MINIMAP_ROI;
  @State private intervalText: string = '0';
  @State private speechRate: number = DEFAULT_SPEECH_RATE;
  @State private allyColor: string = 'unknown';
  @State private pageIndex: number = 0;
  @State private running: boolean = false;
  @State private busy: boolean = false;
  @State private transitioning: boolean = false;
  @State private hasScreenshot: boolean = false;
  @State private collectMode: boolean = false;
  @State private collectCount: number = 0;
  @State private status: string = 'PIM 端侧模式：填写 PIM 服务地址与模型，先导入截图校准小地图，再开始自动播报。';
  @State private captureReport: string = '正在检测自动截屏能力……';
  @State private preview: string = '';
  @State private previewCapturedAt: string = '';
  @State private sourcePreview: string = '';
  @State private sourceAspectRatio: number = 16 / 9;
  @State private cropBounds: number[] = [0, 0, 1, 1];
  @State private imageIssue: string = '';
  @State private reply: string = '';
  @State private count: number = 0;
  @State private settingsError: string = '';
  @State private liveReport: string = '';
  @State private analysisReport: string = '';
  // ── latency display ──
  @State private lastLatencyMs: number = 0;
  @State private lastPassName: string = '';
  private preferences?: preferences.Preferences;
  private savingSettings: boolean = false;
  private settingsDirty: boolean = false;
  private api: BattleApi = new BattleApi();
  private gewu?: GewuLLM;
  private voice?: VoicePlayer;
  private briefings: BattleBriefingGate = new BattleBriefingGate();
  private selected?: Uint8Array;
  private config?: BattleConfig;
  private runRoi: string = '';
  private runIntervalMs: number = 0;
  private pager: SwiperController = new SwiperController();
  private sequence: number = 0;
  private timer: number = -1;
  private lastId: string = '';
  private consentAt: number = 0;
  private lastFrameAt: number = 0;
  private frameWaitMs: number = 30000;
  private nextAnalysisAt: number = 0;
  private backgroundRunning: boolean = false;
  private starting: boolean = false;
  private stopping: boolean = false;
  private disposed: boolean = false;
  private mapQueryReady: boolean = false;

  aboutToAppear(): void {
    this.disposed = false;
    this.restoreSettings();
    this.voice = new VoicePlayer(getContext(this) as common.UIAbilityContext);
    void this.inspect();
    void this.initMapQuery();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    void this.flushSettings();
    this.cloudApiKey = '';
    this.cloudTinyApiKey = '';
    this.selected = undefined;
    this.gewu?.destroy();
    void this.stop();
  }

  private current(sequence: number): boolean {
    return !this.disposed && sequence === this.sequence;
  }

  private async initMapQuery(): Promise<void> {
    try {
      const mq = await MapQuery.getInstance(getContext(this) as common.UIAbilityContext);
      this.api.setMapQuery(mq);
      this.mapQueryReady = true;
    } catch (error) {
      console.error(`MapQuery init failed: ${(error as Error).message}`);
    }
  }

  private restoreSettings(): void {
    try {
      this.preferences = preferences.getPreferencesSync(getContext(this) as common.UIAbilityContext,
        { name: 'cloud_battle_settings' });
      this.mode = this.preferences.getSync('mode', this.mode) as string;
      this.npuDevice = this.preferences.getSync('npuDevice', this.npuDevice) as string;
      this.npuModelType = this.preferences.getSync('npuModelType', this.npuModelType) as string;
      this.npuModelId = this.preferences.getSync('npuModelId', this.npuModelId) as string;
      this.pimEndpoint = this.preferences.getSync('pimEndpoint', this.pimEndpoint) as string;
      this.pimModel = this.preferences.getSync('pimModel', this.pimModel) as string;
      this.cloudEndpoint = this.preferences.getSync('endpoint', this.cloudEndpoint) as string;
      this.cloudApiKey = this.preferences.getSync('apiKey', this.cloudApiKey) as string;
      this.cloudModel = this.preferences.getSync('model', this.cloudModel) as string;
      this.cloudTinyEndpoint = this.preferences.getSync('cloudTinyEndpoint', this.cloudTinyEndpoint) as string;
      this.cloudTinyApiKey = this.preferences.getSync('cloudTinyApiKey', this.cloudTinyApiKey) as string;
      this.cloudTinyModel = this.preferences.getSync('cloudTinyModel', this.cloudTinyModel) as string;
      this.roi = this.preferences.getSync('roi', this.roi) as string;
      this.intervalText = this.preferences.getSync('intervalText', this.intervalText) as string;
      this.speechRate = savedSpeechRate(this.preferences.getSync('speechRate', DEFAULT_SPEECH_RATE) as number);
      this.allyColor = this.preferences.getSync('allyColor', this.allyColor) as string;
      this.settingsError = '';
      let migrate = false;
      if ((this.preferences.getSync('battlePipelineVersion', 0) as number) < 1) {
        migrate = true;
        this.intervalText = '0'; // Reset to new default
      }
      if ((this.preferences.getSync('minimapPresetVersion', 0) as number) < 1) {
        if (this.roi === LEGACY_MINIMAP_ROI) this.roi = DEFAULT_MINIMAP_ROI;
        migrate = true;
      }
      if (migrate) this.saveSettings();
    } catch (_) {
      this.settingsError = '无法读取已保存的配置，请重新输入。';
    }
  }

  private saveSettings(): void {
    try {
      const store = this.preferences || preferences.getPreferencesSync(
        getContext(this) as common.UIAbilityContext, { name: 'cloud_battle_settings' });
      this.preferences = store;
      store.putSync('mode', this.mode);
      store.putSync('npuDevice', this.npuDevice);
      store.putSync('npuModelType', this.npuModelType);
      store.putSync('npuModelId', this.npuModelId);
      store.putSync('pimEndpoint', this.pimEndpoint);
      store.putSync('pimModel', this.pimModel);
      store.putSync('endpoint', this.cloudEndpoint);
      store.putSync('apiKey', this.cloudApiKey);
      store.putSync('model', this.cloudModel);
      store.putSync('cloudTinyEndpoint', this.cloudTinyEndpoint);
      store.putSync('cloudTinyApiKey', this.cloudTinyApiKey);
      store.putSync('cloudTinyModel', this.cloudTinyModel);
      store.putSync('roi', this.roi);
      store.putSync('intervalText', this.intervalText);
      store.putSync('speechRate', this.speechRate);
      store.putSync('allyColor', this.allyColor);
      store.putSync('squareCrop', false);
      store.putSync('battlePipelineVersion', 1);
      store.putSync('minimapPresetVersion', 1);
      this.settingsDirty = true;
      void this.flushSettings();
    } catch (_) {
      this.settingsError = '配置保存失败，下次打开可能需要重新输入。';
    }
  }

  private async flushSettings(): Promise<void> {
    const store = this.preferences;
    if (this.savingSettings || !store) return;
    this.savingSettings = true;
    try {
      while (this.settingsDirty) {
        this.settingsDirty = false;
        await store.flush();
      }
      if (!this.disposed) this.settingsError = '';
    } catch (_) {
      this.settingsDirty = true;
      if (!this.disposed) this.settingsError = '配置保存失败，下次打开可能需要重新输入。';
    } finally {
      this.savingSettings = false;
    }
  }

  private settings(): BattleConfig {
    const m = this.mode;
    if (m === 'npu') {
      const config = new BattleConfig('npu', '', 'qwen3vl', '');
      parseMinimapRoi(this.roi);
      return config;
    }
    const endpoint = m === 'cloud-tiny' ? this.cloudTinyEndpoint.trim()
      : m === 'pim' ? this.pimEndpoint.trim() : this.cloudEndpoint.trim();
    const model = m === 'cloud-tiny' ? this.cloudTinyModel.trim()
      : m === 'pim' ? this.pimModel.trim() : this.cloudModel.trim();
    const apiKey = m === 'pim' ? '' : m === 'cloud-tiny' ? this.cloudTinyApiKey.trim() : this.cloudApiKey.trim();
    const config = new BattleConfig(this.mode, endpoint, model, apiKey);
    validateBattleConfig(config);
    parseMinimapRoi(this.roi);
    return config;
  }

  private report(text: string): void {
    this.status = text;
    console.info(`CloudBattle: ${text}`);
  }

  private async inspect(): Promise<void> {
    try {
      const state = await PhoneScreen.status();
      if (this.disposed) return;
      this.captureReport = state.supported ? '检测到系统授权采集接口；启动后请允许系统录屏授权。' :
        `自动截屏不可用，需要API ${state.requiredApi}公开接口。缺失：${state.missing.join(', ')}。可先导入系统截图完成分析与播报。`;
    } catch (_) {
      if (!this.disposed) this.captureReport = '无法检测自动截屏接口，可先尝试导入系统截图。';
    }
  }

  private async importScreenshot(): Promise<void> {
    if (this.running || this.busy || this.transitioning) return;
    this.busy = true;
    const sequence = ++this.sequence;
    try {
      const bytes = await selectCloudScreenshot();
      if (!bytes || !this.current(sequence)) return;
      const cropped = await cropBattleMinimap(bytes, this.roi, Date.now(), 'import-preview');
      if (!this.current(sequence)) return;
      this.selected = bytes;
      this.hasScreenshot = true;
      this.showCrop(cropped);
      this.reply = '';
      this.status = this.imageIssue || '已在手机裁剪并缩放至768×768；确认预览只包含小地图后，点击分析并播报。';
    } catch (error) {
      if (this.current(sequence)) this.status = `导入失败：${(error as Error).message}`;
    } finally {
      this.busy = false;
    }
  }

  private async previewScreenshot(): Promise<void> {
    if (!this.selected || this.running || this.busy || this.transitioning) return;
    this.busy = true;
    const sequence = ++this.sequence;
    try {
      const cropped = await cropBattleMinimap(this.selected, this.roi, Date.now(), 'import-preview');
      if (this.current(sequence)) {
        this.showCrop(cropped);
        this.status = this.imageIssue || '裁剪预览已更新（768×768），请确认地图完整、没有右侧状态头像。';
      }
    } catch (error) {
      if (this.current(sequence)) this.status = (error as Error).message;
    } finally {
      this.busy = false;
    }
  }

  private async analyzeScreenshot(): Promise<void> {
    if (!this.selected || this.running || this.busy || this.transitioning) return;
    if (!this.mapQueryReady) { this.status = '正在加载地图区域数据……'; return; }
    this.busy = true;
    const sequence = ++this.sequence;
    try {
      const config = this.settings();
      this.api.resetStats();
      this.analysisReport = '';
      this.lastLatencyMs = 0;
      this.lastPassName = '';
      this.status = '正在准备手机语音模型……';
      await LocalNeuralSpeech.prepare(getContext(this) as common.UIAbilityContext);
      if (!this.current(sequence)) return;
      await this.process(this.selected, Date.now(), `import-${Date.now()}`, false, sequence, config, this.roi);
    } catch (error) {
      if (this.current(sequence)) this.status = `分析失败：${(error as Error).message}`;
    } finally {
      if (!this.disposed) this.updateAnalysisReport();
      this.busy = false;
    }
  }

  private async start(): Promise<void> {
    if (this.running || this.busy || this.transitioning) return;
    if (!this.mapQueryReady) { this.status = '正在加载地图区域数据，请稍后重试……'; return; }
    const sequence = ++this.sequence;
    this.starting = true;
    this.transitioning = true;
    try {
      const intervalMs = parseCaptureIntervalMs(this.intervalText);
      const context = getContext(this) as common.UIAbilityContext;
      let config: BattleConfig | undefined;
      if (this.collectMode) {
        parseMinimapRoi(this.roi);
      } else {
        config = this.settings();
      }
      if (!this.collectMode) {
        this.status = '正在准备手机语音模型……';
        await LocalNeuralSpeech.prepare(context);
        if (!this.current(sequence)) return;
      }
      this.report('请允许后台任务通知和系统录屏授权。');
      await notificationManager.requestEnableNotification();
      // Init Gewu for NPU mode
      if (this.mode === 'npu') {
        this.gewu = new GewuLLM(getContext(this) as common.UIAbilityContext);
        this.api.setGewu(this.gewu);
        this.report('正在初始化 NPU Gewu 推理服务……');
        await this.gewu.init(this.npuModelId, this.npuDevice);
      }
      if (!this.current(sequence)) return;
      const state = await PhoneScreen.start(context, '', LIVE_CAPTURE_INTERVAL_MS);
      if (!this.current(sequence)) { await PhoneScreen.stop(); return; }
      if (!state.supported || ['denied', 'error', 'unsupported'].indexOf(state.state) >= 0) {
        throw new Error(state.error || `系统未提供所需API ${state.requiredApi}授权截屏接口，可改用导入截图`);
      }
      const agent = await wantAgent.getWantAgent({
        wants: [{ bundleName: context.abilityInfo.bundleName, abilityName: 'EntryAbility' }],
        operationType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0, wantAgentFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      });
      if (!this.current(sequence)) return;
      try {
        await backgroundTaskManager.startBackgroundRunning(
          context, this.collectMode ? ['audioPlayback'] : ['audioRecording', 'audioPlayback'], agent);
        this.backgroundRunning = true;
      } catch (bgError) {
        // 9800004: system resource service down — non-fatal, app still runs
        this.backgroundRunning = false;
        this.report(`后台任务申请失败（系统服务暂不可用），继续前台运行。`);
      }
      if (!this.current(sequence)) {
        if (this.backgroundRunning) {
          this.backgroundRunning = false;
          await backgroundTaskManager.stopBackgroundRunning(context);
        }
        await PhoneScreen.stop();
        return;
      }
      this.config = config as BattleConfig;
      this.runRoi = this.roi;
      this.runIntervalMs = intervalMs;
      this.api.resetStats();
      this.analysisReport = '';
      this.lastLatencyMs = 0;
      this.lastPassName = '';
      this.running = true;
      this.selected = undefined;
      this.hasScreenshot = false;
      this.preview = '';
      this.previewCapturedAt = '';
      this.sourcePreview = '';
      this.reply = '';
      if (!this.collectMode) this.briefings.reset();
      this.collectCount = 0;
      this.lastId = '';
      this.consentAt = Date.now();
      this.lastFrameAt = this.consentAt;
      this.frameWaitMs = Math.max(30000, (intervalMs + 10000) * 2);
      const modeLabel = this.getModeLabel(this.mode);
      this.liveReport = this.collectMode ? '已保存0张。' : `[${modeLabel}] 采集0帧，已播报0次。`;
      this.imageIssue = '';
      this.report(this.collectMode ? '采集任务已启动；允许录屏后切换到游戏，小地图将保存至系统图库。' :
        `[${modeLabel}] 后台录屏和播报任务已启动；允许录屏后切换到游戏，保持屏幕亮起。`);
      this.schedule(sequence);
    } catch (error) {
      if (this.current(sequence)) {
        await this.stop();
        if (!this.disposed) this.report(`启动失败：${(error as Error).message}`);
      }
    } finally {
      this.starting = false;
      this.transitioning = this.stopping;
    }
  }

  private schedule(sequence: number): void {
    if (this.running && this.current(sequence)) this.timer = setTimeout(() => void this.tick(sequence), 500);
  }

  private async tick(sequence: number): Promise<void> {
    if (!this.running || !this.current(sequence) || this.busy) return;
    this.busy = true;
    try {
      const state = await PhoneScreen.status();
      if (!this.current(sequence)) return;
      this.liveReport = this.collectMode ?
        `采集${state.frames || 0}帧，已保存${this.collectCount}张；${state.width || 0}×${state.height || 0}；采集状态：${state.state}` :
        `采集${state.frames || 0}帧，已播报${this.count}次；${state.width || 0}×${state.height || 0}；` +
        `采集状态：${state.state}；随屏旋转：${state.canvasRotation && state.followRotation ? '已启用' : '未启用'}；` +
        `本机每秒取帧，LLM完成后等待${this.runIntervalMs / 1000}秒。`;
      if (['denied', 'stopped', 'stopped_by_system', 'error', 'unsupported'].indexOf(state.state) >= 0) {
        throw new Error(state.error || '用户或系统已停止屏幕采集');
      }
      if (!state.authorized || state.state !== 'capturing') {
        this.lastFrameAt = Date.now();
        if (Date.now() - this.consentAt > 60000) throw new Error('系统录屏授权等待超时');
        this.status = '等待系统录屏授权，请在系统弹窗中允许。';
        return;
      }
      if (state.privateScene) {
        this.lastFrameAt = Date.now();
        this.status = this.collectMode ? '系统报告隐私画面，已暂停采集。' : '系统报告隐私画面，已暂停上传。';
        return;
      }
      // Check post-LLM wait interval: skip frame analysis until wait time elapses
      if (!this.collectMode && Date.now() < this.nextAnalysisAt) {
        this.status = `LLM 完成后冷却中，${Math.ceil((this.nextAnalysisAt - Date.now()) / 1000)}秒后可分析下一帧。`;
        return;
      }
      const frame = await PhoneScreen.read(this.lastId);
      if (!this.current(sequence)) return;
      if (!frame) {
        if (state.error) throw new Error(`截图取帧失败：${state.error}`);
        if (Date.now() - this.lastFrameAt > this.frameWaitMs) {
          throw new Error('录屏已授权但长时间没有新截图，请检查录屏是否仍在运行、游戏是否限制采集。');
        }
        this.status = '录屏已授权，等待下一张游戏截图……';
        return;
      }
      this.lastFrameAt = Date.now();
      this.lastId = frame.id;
      if (this.collectMode) {
        await this.collectFrame(new Uint8Array(frame.bytes), frame.capturedAt, frame.id,
          sequence, this.runRoi);
      } else {
        await this.process(new Uint8Array(frame.bytes), frame.capturedAt, frame.id,
          true, sequence, this.config!, this.runRoi);
      }
    } catch (error) {
      if (this.current(sequence)) {
        if (error instanceof CloudFrameExpiredError) {
          this.reply = '';
          this.report(`${error.message}；继续等待新画面，保持云端请求间隔。`);
        } else if (error instanceof BattleLlmError) {
          // LLM 返回无效内容(JSON 不合法/截断/为空):跳过本帧,任务继续运行。
          this.reply = '';
          this.report(`${error.message}；已跳过本帧，继续观察下一画面。`);
        } else {
          await this.stop();
          if (!this.disposed) this.report(`已停止：${(error as Error).message}`);
        }
      }
    } finally {
      if (!this.disposed) this.updateAnalysisReport();
      this.busy = false;
      this.schedule(sequence);
    }
  }

  private async process(bytes: Uint8Array, capturedAt: number, frameId: string, live: boolean,
    sequence: number, config: BattleConfig, roi: string): Promise<void> {
    const maxAgeMs = live ? LIVE_FRAME_MAX_AGE_MS : CLOUD_FRAME_MAX_AGE_MS;
    assertCloudFrameFresh(capturedAt, maxAgeMs);
    const current = await cropBattleMinimap(bytes, roi, capturedAt, frameId);
    if (!this.current(sequence)) return;
    this.showCrop(current);
    if (this.imageIssue) {
      this.reply = '';
      this.report(this.imageIssue);
      return;
    }
    assertCloudFrameFresh(capturedAt, maxAgeMs);
    this.reply = '';
    this.previewCapturedAt = live ? new Date(capturedAt).toTimeString().slice(0, 8) : '';
    const modeLabel = this.getModeLabel(config.mode);
    let result: BattleResult;
    if (config.mode === 'npu') {
      // NPU: save cropped minimap to temp file, then call Gewu
      const context = getContext(this) as common.UIAbilityContext;
      const imagePath = await saveMinimapForNpu(current, context.cacheDir);
      this.report(`正在向本地 NPU 发送小地图……`);
      result = await this.api.analyzeNpu(imagePath, capturedAt, live, this.npuModelType, this.npuModelId, this.npuDevice);
    } else {
      this.report(`正在向${modeLabel}发送小地图(768×768)……`);
      result = await this.api.analyze(config, current, live);
    }
    if (!this.current(sequence)) return;
    // Post-LLM wait interval: wait after LLM completes before next analysis
    if (live) {
      this.nextAnalysisAt = Date.now() + this.runIntervalMs;
    }
    if (live) {
      const state = await PhoneScreen.status();
      if (!this.current(sequence)) return;
      if (!state.authorized || state.state !== 'capturing' || state.privateScene) {
        throw new Error('当前屏幕采集已停止或处于隐私画面，取消本次播报');
      }
    }
    assertCloudFrameFresh(capturedAt, maxAgeMs);
    this.lastLatencyMs = result.latencyMs;
    this.lastPassName = result.passName;
    this.reply = result.text;
    this.showBattleNotification(result, config.mode);
    if (live && !this.briefings.shouldSpeak(result.text, Date.now())) {
      this.report(quietBriefing(result.text) ? '本帧没有可靠的新提醒，保持安静，继续观察。' : '相同提醒刚播报过，继续观察新动向。');
      return;
    }
    this.report('已收到战况，正在用手机语音模型合成并播报……');
    // 语音播报格式：战况文本 + 模式 + 时延 + 温度挡位。TTS 不认识英文缩写和阿拉伯数字，
    // 模式与时延手工转成中文，例如"敌方打野出现在下路。恩皮尤模式。二点三秒。温度挡位温热。"
    const spokenText = `${result.text.replace(/[。.!！?？]+$/, '')}。` +
      `${spokenModeName(config.mode)}模式。${spokenLatency(result.latencyMs)}。温度挡位${this.thermalLabel()}。`;
    await this.voice!.play({ frame_id: frameId, text: spokenText, captured_at: capturedAt }, '', true,
      maxAgeMs, this.speechRate);
    if (!this.current(sequence)) return;
    if (live) this.briefings.didSpeak(result.text, Date.now());
    ++this.count;
    this.report(`第${this.count}条播报完成 · ${result.latencyMs}ms · ${live ? '等待下一张截图。' : '本次解说仅对应所选截图。'}`);
  }

  private async stop(): Promise<void> {
    ++this.sequence;
    this.running = false;
    this.config = undefined;
    this.briefings.reset();
    clearTimeout(this.timer);
    this.timer = -1;
    this.api.cancel();
    this.voice?.cancel();
    try { this.gewu?.destroy(); } catch (_e) { /* native may not be compiled */ }
    this.gewu = undefined;
    if (this.stopping) return;
    this.stopping = true;
    this.transitioning = true;
    try {
      await PhoneScreen.stop();
    } catch (_) {
      if (!this.disposed) this.captureReport = '停止系统采集失败，请从系统录屏提示中结束采集。';
    } finally {
      if (this.backgroundRunning) {
        this.backgroundRunning = false;
        try { await backgroundTaskManager.stopBackgroundRunning(getContext(this) as common.UIAbilityContext); }
        catch (_) { if (!this.disposed) this.captureReport = '后台任务停止失败，请退出应用。'; }
      }
      this.stopping = false;
      this.transitioning = this.starting;
      if (!this.disposed) this.status = '已停止，后续回复不会继续播报。';
    }
  }

  private editable(): boolean {
    return !this.running && !this.busy && !this.transitioning;
  }

  private async previewVoice(): Promise<void> {
    if (!this.editable()) return;
    this.busy = true;
    const sequence = ++this.sequence;
    try {
      this.status = '正在合成战况试听……';
      await this.voice!.play({ frame_id: 'speech-preview', text: SPEECH_PREVIEW }, '', true,
        CLOUD_FRAME_MAX_AGE_MS, this.speechRate);
      if (this.current(sequence)) this.status = '试听完成；这是一条示例，不是实际战况。';
    } catch (error) {
      if (this.current(sequence)) this.status = `试听失败：${(error as Error).message}`;
    } finally {
      this.busy = false;
    }
  }

  private cropChanged(): void {
    this.preview = '';
    this.previewCapturedAt = '';
    this.sourcePreview = '';
    this.imageIssue = '';
    this.saveSettings();
  }

  private showCrop(cropped: CloudImage): void {
    this.preview = cropped.url;
    this.previewCapturedAt = '';
    this.sourcePreview = cropped.sourcePreview || '';
    this.imageIssue = cropped.issue || '';
    this.sourceAspectRatio = cropped.sourceAspectRatio || 16 / 9;
    this.cropBounds = cropped.cropBounds || [0, 0, 1, 1];
  }

  private minimapsDir: string = '';

  private async saveMinimapToGallery(bytes: Uint8Array, capturedAt: number): Promise<void> {
    const context = getContext(this) as common.UIAbilityContext;
    if (!this.minimapsDir) {
      this.minimapsDir = `${context.filesDir}/minimaps`;
      try { fs.mkdirSync(this.minimapsDir); } catch (_) { /* exists */ }
    }
    const buf: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    const path = `${this.minimapsDir}/minimap_${new Date(capturedAt).getTime()}_${this.collectCount + 1}.jpg`;
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY);
    try {
      fs.writeSync(file.fd, buf);
    } finally {
      fs.closeSync(file);
    }
    this.collectCount++;
    this.status = this.collectCount === 1 ?
      `已保存第 1 张小地图。目录：${this.minimapsDir}` : `已保存第 ${this.collectCount} 张小地图 · ${new Date(capturedAt).toTimeString().slice(0, 8)}`;
  }

  private async collectFrame(bytes: Uint8Array, capturedAt: number, frameId: string,
    sequence: number, roi: string): Promise<void> {
    try {
      const result = await cropCloudMinimap(bytes, roi, capturedAt, frameId);
      if (!this.current(sequence)) return;
      const info = result;
      this.showCrop(info);
      if (this.imageIssue) {
        this.report(this.imageIssue);
        return;
      }
      if (info.packedBytes) {
        await this.saveMinimapToGallery(info.packedBytes, capturedAt);
        if (this.current(sequence)) {
          this.report(`第 ${this.collectCount} 张小地图已保存到系统图库。`);
        }
      }
    } catch (error) {
      if (this.current(sequence)) {
        this.report(`保存失败：${(error as Error).message}`);
      }
    }
  }

  private useRecommendedCrop(): void {
    if (!this.editable()) return;
    this.roi = DEFAULT_MINIMAP_ROI;
    this.cropChanged();
    if (this.hasScreenshot) void this.previewScreenshot();
  }

  private adjustCrop(shift: number, grow: number): void {
    if (!this.editable()) return;
    try {
      const region = parseMinimapRoi(this.roi);
      region[2] = Math.max(0.02, Math.min(1, region[2] + grow));
      region[0] = Math.max(0, Math.min(1 - region[2], region[0] + shift));
      this.roi = region.map((value: number) => Number(value.toFixed(4))).join(',');
      this.cropChanged();
      if (this.hasScreenshot) void this.previewScreenshot();
    } catch (_) {
      this.status = '请先填写有效的小地图范围，或使用推荐范围。';
    }
  }

  private getCurrentEndpoint(): string {
    if (this.mode === 'cloud-tiny') return this.cloudTinyEndpoint;
    if (this.mode === 'pim') return this.pimEndpoint;
    return this.cloudEndpoint;
  }

  private setCurrentEndpoint(value: string): void {
    if (this.mode === 'cloud-tiny') { this.cloudTinyEndpoint = value; }
    else if (this.mode === 'pim') { this.pimEndpoint = value; }
    else { this.cloudEndpoint = value; }
  }

  private getCurrentModel(): string {
    if (this.mode === 'cloud-tiny') return this.cloudTinyModel;
    if (this.mode === 'pim') return this.pimModel;
    return this.cloudModel;
  }

  private setCurrentModel(value: string): void {
    if (this.mode === 'cloud-tiny') { this.cloudTinyModel = value; }
    else if (this.mode === 'pim') { this.pimModel = value; }
    else { this.cloudModel = value; }
  }

  private getModelLabel(mode: string): string {
    if (mode === 'npu') return 'qwen3-vl-4b';
    if (mode === 'pim') return 'qwen3-vl-4b';
    if (mode === 'cloud-tiny') return this.cloudTinyModel;
    return this.cloudModel;
  }

  /** 温度挡位(thermal level 0-7)转中文标签,读取失败返回"未知"。 */
  private thermalLabel(): string {
    const names: string[] = ['凉爽', '正常', '温热', '发热', '过热', '紧急预备', '紧急状态', '强保状态'];
    try {
      const level: number = thermal.getThermalLevel();
      return level >= 0 && level < names.length ? names[level] : '未知';
    } catch (_e) {
      return '未知';
    }
  }

  private getModeLabel(mode: string): string {
    if (mode === 'npu') return 'NPU';
    if (mode === 'cloud-tiny') return '云端·轻量';
    if (mode === 'pim') return 'PIM';
    return '云端';
  }

  private showBattleNotification(result: BattleResult, mode: string): void {
    try {
      const modelLabel = this.getModelLabel(mode);
      const text = `${result.text}`;
      // 统一格式:模式 · 模型 · 时延 · 温度挡位 · 战况文本。前台 toast 弹窗,后台系统
      // 通知横幅(标题承载"模式 · 模型 · 时延 · 温度挡位",正文承载战况文本)。
      const modeText = mode === 'npu' ? 'NPU' : mode === 'pim' ? 'PIM' : '云端';
      const head = `${modeText} · ${modelLabel} · ${result.latencyMs}ms · ${this.thermalLabel()}`;
      if (CaptureFeedback.isForeground()) {
        try {
          promptAction.showToast({ message: `${head} · ${text}`, duration: 3500 });
        } catch (_e) {
          // toast non-critical
        }
        return;
      }
      const request: notificationManager.NotificationRequest = {
        id: Date.now(),
        content: {
          contentType: notification.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: head,
            text: text,
          },
        },
        slotType: notification.SlotType.SOCIAL_COMMUNICATION,
      };
      notificationManager.publish(request).catch((err: Error) => {
        console.warn(`CloudBattle battle notification failed: ${err.message}`);
      });
    } catch (_e) {
      // non-critical
    }
  }

  private updateAnalysisReport(): void {
    if (this.collectMode) { this.analysisReport = ''; return; }
    const stats = this.api.stats();
    if (!stats.requests) { this.analysisReport = ''; return; }
    const modeLabel = this.getModeLabel(this.mode);
    this.analysisReport = `本次${modeLabel}请求${stats.requests}次，最近耗时${(stats.lastLatencyMs / 1000).toFixed(1)}秒。`;
    if (stats.usageResponses) {
      this.analysisReport += `已知输入${stats.inputTokens}、输出${stats.outputTokens} token` +
        `（${stats.usageResponses}次返回用量，不含未返回用量的请求）。`;
    } else this.analysisReport += '接口尚未返回token用量，实际计费以平台为准。';
    const playbackAgeMs = this.voice?.lastPlaybackAgeMs;
    if (playbackAgeMs !== undefined) {
      this.analysisReport += `最近开播时画面已过${(playbackAgeMs / 1000).toFixed(1)}秒。`;
    }
  }

  // ── UI ──────────────────────────────────────────────────────────────────

  build() {
    Column() {
      Row() {
        Column({ space: 3 }) {
          Text('TACTIC').fontSize(12).fontWeight(FontWeight.Medium).letterSpacing(3).fontColor('#737373')
          Text('战局助手').fontSize(20).fontWeight(FontWeight.Medium).fontColor('#171717')
        }.alignItems(HorizontalAlign.Start)
        Blank()
        Text(this.pageIndex === 0 ? '开始' : '配置').fontSize(13).fontColor('#737373')
          .padding({ left: 16, right: 16, top: 8, bottom: 8 }).backgroundColor('#ECECE9').borderRadius(20)
      }.width('100%').padding({ left: 26, right: 26, top: 20, bottom: 18 })
      Swiper(this.pager) {
        this.homePage()
        this.settingsPage()
      }.layoutWeight(1).loop(false).indicator(false).index(this.pageIndex)
        .onChange((index: number) => { this.pageIndex = index; })
      Row({ space: 10 }) {
        Circle().width(6).height(6).fill(this.pageIndex === 0 ? '#737373' : '#D4D4D4')
        Circle().width(6).height(6).fill(this.pageIndex === 1 ? '#737373' : '#D4D4D4')
      }.height(34).justifyContent(FlexAlign.Center).width('100%')
    }.width('100%').height('100%').backgroundColor('#F7F7F5')
  }

  @Builder
  private homePage() {
    Scroll() {
      Column({ space: 22 }) {
        Column({ space: 10 }) {
          Text('看见战局\n听见机会').fontSize(34).fontWeight(FontWeight.Medium)
            .fontColor('#171717').textAlign(TextAlign.Center).lineHeight(44)
          Text('只听关键的一句。').fontSize(14).fontColor('#737373')
        }.width('100%').margin({ top: 22 })
        Stack() {
          Circle().width(202).height(202).fill('#F7F7F5').stroke('#DDDDDA').strokeWidth(1)
          Button({ type: ButtonType.Circle }) {
            Column({ space: 9 }) {
              Text(this.running || this.busy || this.transitioning ? '停止' :
                this.collectMode ? '采集' : '开始')
                .fontSize(30).fontWeight(FontWeight.Medium).fontColor('#FFFFFF')
              Text(this.running ? (this.collectMode ? '正在采集小地图' : '正在聆听战局') :
                this.busy || this.transitioning ? '取消当前任务' :
                this.collectMode ? '保存小地图至图库' : '自动战况播报')
                .fontSize(12).fontColor('#C9C9C9')
            }
          }.width(176).height(176).backgroundColor('#171717')
            .onClick(() => {
              if (this.running || this.busy || this.transitioning) { void this.stop(); }
              else { void this.start(); }
            })
        }.width('100%').height(214)
        Column({ space: 12 }) {}.width('100%')
        Row({ space: 10 }) {
          Text('📦 采集模式').fontSize(14).fontColor('#404040')
          Text('仅保存小地图到图库，不发送推理').fontSize(12).fontColor('#898989').layoutWeight(1)
          Toggle({ type: ToggleType.Switch, isOn: this.collectMode })
            .selectedColor('#171717')
            .enabled(!this.running && !this.busy && !this.transitioning)
            .onChange((value: boolean) => { this.collectMode = value; })
        }.width('100%').padding(14).backgroundColor('#FFFFFF').borderRadius(14)
        Column({ space: 12 }) {
          Button(this.collectMode ? '＋  导入系统截图' : '＋  导入系统截图', { type: ButtonType.Normal }).width('100%').height(52)
            .fontSize(15).fontColor('#171717').backgroundColor('#FFFFFF').borderRadius(18)
            .border({ width: 1, color: '#E5E5E1' }).enabled(this.editable())
            .onClick(() => { void this.importScreenshot(); })
          Text(this.collectMode ? '采集模式 · 截图存入图库不分析' : '静态截图分析 · 导入后先确认裁剪').fontSize(12).fontColor('#898989')
          Text('滑动进入配置  →').fontSize(12).fontColor('#737373')
            .onClick(() => { this.pager.changeIndex(1, true); })
        }.width('100%')
        if (this.hasScreenshot && !this.running) {
          Column({ space: 12 }) {
            Row() {
              Text('截图分析').fontSize(15).fontWeight(FontWeight.Medium).fontColor('#171717')
              Blank()
              Text('静态').fontSize(12).fontColor('#898989')
            }.width('100%')
            if (this.preview) {
              Image(this.preview).width(192).height(192).objectFit(ImageFit.Contain).borderRadius(12)
            }
            Button('分析这张截图并播报', { type: ButtonType.Normal }).width('100%').height(46)
              .fontSize(14).backgroundColor('#171717').fontColor('#FFFFFF').borderRadius(14)
              .enabled(this.editable() && this.preview.length > 0 && !this.imageIssue && this.mapQueryReady)
              .onClick(() => { void this.analyzeScreenshot(); })
            if (!this.mapQueryReady) {
              Text('正在加载地图区域数据，请稍候……').fontSize(12).fontColor('#A04732')
            }
            Text('仅解说所选截图，不代表此刻的实时战况。').fontSize(12).fontColor('#898989')
          }.width('100%').padding(18).backgroundColor('#FFFFFF').borderRadius(22)
        }
        Column({ space: 12 }) {
          Row({ space: 7 }) {
            Circle().width(6).height(6).fill(this.running ? '#171717' : '#B4B4B4')
            Text(this.running ? (this.collectMode ? '采集进行中' : '播报已开启') : this.busy || this.transitioning ? '正在处理' : '准备就绪')
              .fontSize(12).fontColor('#737373')
            Blank()
            Text(this.collectMode ? `${this.collectCount} 张已保存` : `${this.count} 次播报`).fontSize(12).fontColor('#898989')
          }.width('100%')
          if (this.reply) {
            Text(this.reply).fontSize(22).fontWeight(FontWeight.Medium).lineHeight(32)
              .fontColor('#171717').width('100%')
          }
          // Latency overlay on game screen area
          if (this.lastLatencyMs > 0 && this.reply) {
            Row({ space: 8 }) {
              Text(`⏱ LLM ${this.lastLatencyMs}ms`).fontSize(18).fontWeight(FontWeight.Medium)
                .fontColor('#171717').textAlign(TextAlign.Center)
            }.width('100%').justifyContent(FlexAlign.Center).padding({ top: 4, bottom: 4 })
            if (this.lastPassName) {
              Text(`${this.lastPassName} 判定`).fontSize(13).fontColor('#898989')
                .width('100%').textAlign(TextAlign.Center)
            }
          }
          Text(this.status).fontSize(13).fontColor('#737373').lineHeight(21).width('100%')
          if (this.liveReport) { Text(this.liveReport).fontSize(12).fontColor('#898989').width('100%') }
          if (this.analysisReport) { Text(this.analysisReport).fontSize(12).fontColor('#898989').lineHeight(19).width('100%') }
          if (this.imageIssue) {
            Text('未上传黑帧，也不会触发语音。配置页可对照原始帧检查。').fontSize(12).fontColor('#A04732')
          }
          if (this.settingsError) { Text(this.settingsError).fontSize(12).fontColor('#A04732') }
        }.width('100%').padding(20).backgroundColor('#FFFFFF').borderRadius(22)
      }.width('100%').padding({ left: 26, right: 26, bottom: 20 })
    }.width('100%').height('100%').scrollBar(BarState.Off)
  }

  @Builder
  private settingsPage() {
    Scroll() {
      Column({ space: 20 }) {
        Column({ space: 8 }) {
          Text('按你的节奏').fontSize(30).fontWeight(FontWeight.Medium).fontColor('#171717')
          Text('修改即保存，下次打开自动恢复。').fontSize(13).fontColor('#737373')
          if (!this.editable()) { Text('停止当前任务后可修改配置。').fontSize(12).fontColor('#898989') }
          if (this.settingsError) { Text(this.settingsError).fontSize(12).fontColor('#A04732') }
        }.alignItems(HorizontalAlign.Start).width('100%').margin({ top: 14 })

        // ── Mode selector ──
        Column({ space: 14 }) {
          Text('推理模式').fontSize(16).fontWeight(FontWeight.Medium).fontColor('#171717').width('100%')
          Row({ space: 8 }) {
            Button('PIM 端侧')
              .layoutWeight(1).height(40).fontSize(12)
              .backgroundColor(this.mode === 'pim' ? '#171717' : '#F2F2EF')
              .fontColor(this.mode === 'pim' ? '#FFFFFF' : '#737373')
              .borderRadius(12).enabled(this.editable())
              .onClick(() => { this.mode = 'pim'; this.saveSettings(); })
            Button('云端')
              .layoutWeight(1).height(40).fontSize(12)
              .backgroundColor(this.mode === 'cloud' ? '#171717' : '#F2F2EF')
              .fontColor(this.mode === 'cloud' ? '#FFFFFF' : '#737373')
              .borderRadius(12).enabled(this.editable())
              .onClick(() => { this.mode = 'cloud'; this.saveSettings(); })
            Button('云端·轻量')
              .layoutWeight(1).height(40).fontSize(12)
              .backgroundColor(this.mode === 'cloud-tiny' ? '#171717' : '#F2F2EF')
              .fontColor(this.mode === 'cloud-tiny' ? '#FFFFFF' : '#737373')
              .borderRadius(12).enabled(this.editable())
              .onClick(() => { this.mode = 'cloud-tiny'; this.saveSettings(); })
            Button('NPU')
              .layoutWeight(1).height(40).fontSize(12)
              .backgroundColor(this.mode === 'npu' ? '#171717' : '#F2F2EF')
              .fontColor(this.mode === 'npu' ? '#FFFFFF' : '#737373')
              .borderRadius(12).enabled(this.editable())
              .onClick(() => { this.mode = 'npu'; this.saveSettings(); })
          }.width('100%')
          Text(this.mode === 'npu' ?
            'NPU 端侧模式：手机本地 Gewu 推理服务，坐标 0-1000 归一化输出。' :
            this.mode === 'cloud-tiny' ?
            '云端轻量模式：API Key 认证，坐标 0-1000 归一化输出（与 PIM 一致）。' :
            this.mode === 'pim' ?
            'PIM 端侧模式：本地 PIM 服务，坐标 0-1000 归一化输出，无需 API Key。' :
            '云端模式：需要 API Key 认证，坐标在图像像素空间输出。')
            .fontSize(12).fontColor('#898989').lineHeight(19)
        }.width('100%').padding(20).backgroundColor('#FFFFFF').borderRadius(22)

        // ── Connection (mode-specific) ──
        if (this.mode === 'npu') {
          Column({ space: 14 }) {
            Text('NPU 端侧配置').fontSize(16).fontWeight(FontWeight.Medium).fontColor('#171717').width('100%')
            this.fieldLabel('推理设备', '当前仅支持 knpu')
            TextInput({ text: this.npuDevice, placeholder: 'knpu' })
              .height(48).fontSize(14).backgroundColor('#F2F2EF').borderRadius(13).enabled(false)
            this.fieldLabel('模型类型', '视觉模型架构')
            TextInput({ text: this.npuModelType, placeholder: 'qwen3vl' })
              .height(48).fontSize(14).backgroundColor('#F2F2EF').borderRadius(13).enabled(false)
            this.fieldLabel('模型 ID', '/data/storage/el2/base/files/ 下的目录名')
            TextInput({ text: this.npuModelId, placeholder: 'Qwen3vl-AIKernel' })
              .height(48).fontSize(14).backgroundColor('#F2F2EF').borderRadius(13).enabled(this.editable())
              .onChange((value: string) => { this.npuModelId = value; this.saveSettings(); })
          }.width('100%').padding(20).backgroundColor('#FFFFFF').borderRadius(22)
        } else {
        Column({ space: 14 }) {
          Text(this.mode === 'cloud-tiny' ? '云端·轻量连接' : this.mode === 'pim' ? 'PIM 服务' : '云端连接')
            .fontSize(16).fontWeight(FontWeight.Medium).fontColor('#171717').width('100%')
          this.fieldLabel('接口 URL', 'OpenAI 兼容接口地址，自动补全 /v1/chat/completions')
          TextInput({ text: this.getCurrentEndpoint(),
            placeholder: this.mode === 'pim' ? 'http://169.254.28.79:8080' : 'https://…/compatible-mode/v1' })
            .height(48).fontSize(13).backgroundColor('#F2F2EF').borderRadius(13).enabled(this.editable())
            .onChange((value: string) => { this.setCurrentEndpoint(value); this.saveSettings(); })
          this.fieldLabel('模型 ID', this.mode === 'pim' ?
            'PIM 端侧模型名称，如 qwen3-vl-4b-w4a16-rknn-768-768-g32' :
            '使用平台实际提供、支持图片输入的模型 ID')
          TextInput({ text: this.getCurrentModel(),
            placeholder: this.mode === 'pim' ? 'qwen3-vl-4b-w4a16-rknn-768-768-g32' : this.mode === 'cloud-tiny' ? 'qwen3.5-27b' : 'qwen4-max' })
            .height(48).fontSize(14).backgroundColor('#F2F2EF').borderRadius(13).enabled(this.editable())
            .onChange((value: string) => { this.setCurrentModel(value); this.saveSettings(); })
          if (this.mode === 'cloud' || this.mode === 'cloud-tiny') {
            this.fieldLabel('API Key', '仅保存在本机，输入内容已隐藏')
            TextInput({ text: this.mode === 'cloud-tiny' ? this.cloudTinyApiKey : this.cloudApiKey,
              placeholder: '输入 API Key' }).type(InputType.Password)
              .height(48).fontSize(14).backgroundColor('#F2F2EF').borderRadius(13).enabled(this.editable())
              .onChange((value: string) => {
                if (this.mode === 'cloud-tiny') { this.cloudTinyApiKey = value; }
                else { this.cloudApiKey = value; }
                this.saveSettings();
              })
          }
        }.width('100%').padding(20).backgroundColor('#FFFFFF').borderRadius(22)
        }

        Column({ space: 14 }) {
          Text('语音播报').fontSize(16).fontWeight(FontWeight.Medium).fontColor('#171717').width('100%')
          this.fieldLabel('播报语速', '离线中文女声 · 默认均衡，优先吐字清晰')
          Select([{ value: '清晰 · 1.00 倍' }, { value: '均衡 · 1.08 倍' }, { value: '利落 · 1.18 倍' }])
            .selected(this.speechRate === 1.0 ? 0 : this.speechRate === 1.18 ? 2 : 1)
            .value(this.speechRate === 1.0 ? '清晰 · 1.00 倍' : this.speechRate === 1.18 ? '利落 · 1.18 倍' : '均衡 · 1.08 倍')
            .font({ size: 14 }).fontColor('#171717').backgroundColor('#F2F2EF').borderRadius(13)
            .width('100%').height(48).enabled(this.editable())
            .onSelect((index: number) => {
              this.speechRate = index === 0 ? 1.0 : index === 2 ? 1.18 : DEFAULT_SPEECH_RATE;
              this.saveSettings();
            })
          Button('试听战况语音', { type: ButtonType.Normal }).width('100%').height(44)
            .backgroundColor('#F2F2EF').fontColor('#171717').fontSize(13).borderRadius(13)
            .enabled(this.editable()).onClick(() => { void this.previewVoice(); })
          Text('试听内容为示例，不上传图片。自动播报略过无明确动向和不清晰的判断，相同提醒至少间隔 20 秒。')
            .fontSize(12).fontColor('#898989').lineHeight(19)
        }.width('100%').padding(20).backgroundColor('#FFFFFF').borderRadius(22)

        Column({ space: 14 }) {
          Text('采集与识别').fontSize(16).fontWeight(FontWeight.Medium).fontColor('#171717').width('100%')
          this.fieldLabel('LLM 完成后等待 · 秒', '0–300 秒；默认 0 表示立即分析下一帧。设得越大，两次分析间隔越长。')
          TextInput({ text: this.intervalText, placeholder: '0' }).type(InputType.Number)
            .height(48).fontSize(14).backgroundColor('#F2F2EF').borderRadius(13).enabled(this.editable())
            .onChange((value: string) => { this.intervalText = value; this.saveSettings(); })
          Text('每次 LLM 请求完成后，等待指定秒数再取下一帧分析。设置为 0 则 LLM 一返回立即分析最新帧。')
            .fontSize(12).fontColor('#898989').lineHeight(19)
          this.fieldLabel('我方英雄标记边框', '看头像边缘红蓝环，不看头像本身颜色；灰色是血量变化，未校准只做中性报点')
          Select([{ value: '未校准' }, { value: '蓝色是我方' }, { value: '红色是我方' }])
            .selected(this.allyColor === 'blue' ? 1 : this.allyColor === 'red' ? 2 : 0)
            .value(this.allyColor === 'blue' ? '蓝色是我方' : this.allyColor === 'red' ? '红色是我方' : '未校准')
            .font({ size: 14 }).fontColor('#171717').backgroundColor('#F2F2EF').borderRadius(13)
            .width('100%').height(48).enabled(this.editable())
            .onSelect((index: number) => {
              this.allyColor = index === 1 ? 'blue' : index === 2 ? 'red' : 'unknown';
              this.saveSettings();
            })
          this.fieldLabel('小地图范围', '左边距,上边距,宽,高 · 均为画面 0–1 比例')
          TextInput({ text: this.roi, placeholder: DEFAULT_MINIMAP_ROI })
            .height(48).fontSize(14).backgroundColor('#F2F2EF').borderRadius(13).enabled(this.editable())
            .onChange((value: string) => { this.roi = value; this.cropChanged(); })
          Button('使用当前横屏布局推荐范围', { type: ButtonType.Normal }).width('100%').height(42)
            .backgroundColor('#F2F2EF').fontColor('#171717').fontSize(13).borderRadius(13)
            .enabled(this.editable()).onClick(() => { this.useRecommendedCrop(); })
          Row({ space: 6 }) {
            Button('左移').layoutWeight(1).fontSize(12).height(38).padding({ left: 0, right: 0 }).backgroundColor('#F2F2EF').fontColor('#171717')
              .enabled(this.editable()).onClick(() => { this.adjustCrop(-0.005, 0); })
            Button('右移').layoutWeight(1).fontSize(12).height(38).padding({ left: 0, right: 0 }).backgroundColor('#F2F2EF').fontColor('#171717')
              .enabled(this.editable()).onClick(() => { this.adjustCrop(0.005, 0); })
            Button('收窄').layoutWeight(1).fontSize(12).height(38).padding({ left: 0, right: 0 }).backgroundColor('#F2F2EF').fontColor('#171717')
              .enabled(this.editable()).onClick(() => { this.adjustCrop(0, -0.005); })
            Button('加宽').layoutWeight(1).fontSize(12).height(38).padding({ left: 0, right: 0 }).backgroundColor('#F2F2EF').fontColor('#171717')
              .enabled(this.editable()).onClick(() => { this.adjustCrop(0, 0.005); })
          }.width('100%')
          Text('小地图裁剪后统一缩放至 768×768 送入模型。保持地图原始宽高比，完整上传白框选区。')
            .fontSize(12).fontColor('#898989')
          Text('按原图坐标裁剪，不自动改动图片方向或范围。自动录屏会随设备旋转；请先用静态截图校准小地图。')
            .fontSize(12).fontColor('#898989').lineHeight(19)
          if (this.hasScreenshot) {
            Button('刷新所选截图的裁剪预览', { type: ButtonType.Normal }).width('100%').height(44)
              .backgroundColor('#F2F2EF').fontColor('#171717').fontSize(13).borderRadius(13)
              .enabled(this.editable()).onClick(() => { void this.previewScreenshot(); })
          }
        }.width('100%').padding(20).backgroundColor('#FFFFFF').borderRadius(22)
        if (this.sourcePreview || this.preview) {
          Column({ space: 12 }) {
            Text('采集检查 · 仅在手机预览').fontSize(15).fontWeight(FontWeight.Medium).fontColor('#171717').width('100%')
            if (this.sourcePreview) {
              Text('原始帧 · 白框为实际选区，不上传整图').fontSize(12).fontColor('#737373').width('100%')
              Stack({ alignContent: Alignment.TopStart }) {
                Image(this.sourcePreview).width('100%').height('100%').objectFit(ImageFit.Contain)
                Rect().width(`${this.cropBounds[2] * 100}%`).height(`${this.cropBounds[3] * 100}%`)
                  .position({ x: `${this.cropBounds[0] * 100}%`, y: `${this.cropBounds[1] * 100}%` })
                  .fill(Color.Transparent).stroke('#FFFFFF').strokeWidth(2)
              }.width('100%').aspectRatio(this.sourceAspectRatio).backgroundColor('#ECECE9')
            }
            if (this.preview) {
              Text(this.imageIssue ? '裁剪图 · 已拦截上传' : '实际发送的小地图 (768×768)').fontSize(12).fontColor('#737373').width('100%')
              if (this.previewCapturedAt) {
                Text(`分析帧采集于 ${this.previewCapturedAt}`).fontSize(12).fontColor('#737373').width('100%')
              }
              Image(this.preview).width(210).height(210).objectFit(ImageFit.Contain).backgroundColor('#ECECE9')
            }
            if (this.imageIssue) { Text(this.imageIssue).fontSize(12).fontColor('#A04732').lineHeight(20) }
          }.width('100%').padding(20).backgroundColor('#FFFFFF').borderRadius(22)
        }
        Column({ space: 10 }) {
          Text('运行状态').fontSize(14).fontWeight(FontWeight.Medium).fontColor('#171717').width('100%')
          Text(this.captureReport).fontSize(12).fontColor('#737373').lineHeight(20).width('100%')
          Text('允许系统录屏时请选择整个屏幕。开启后切到游戏并保持屏幕亮起；全黑帧会跳过，继续等待下一帧。')
            .fontSize(12).fontColor('#898989').lineHeight(20)
          if (!this.mapQueryReady) {
            Text('地图区域数据加载中，启动前请等待完成。').fontSize(12).fontColor('#A04732')
          }
        }.width('100%').padding(20).backgroundColor('#FFFFFF').borderRadius(22)
      }.width('100%').padding({ left: 26, right: 26, bottom: 20 })
    }.width('100%').height('100%').scrollBar(BarState.Off)
  }

  @Builder
  private fieldLabel(title: string, note: string) {
    Column({ space: 5 }) {
      Text(title).fontSize(13).fontWeight(FontWeight.Medium).fontColor('#404040')
      Text(note).fontSize(11).fontColor('#898989').lineHeight(17)
    }.alignItems(HorizontalAlign.Start).width('100%')
  }
}