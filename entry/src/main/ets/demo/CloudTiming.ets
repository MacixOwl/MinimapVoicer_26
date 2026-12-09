export const CLOUD_FRAME_MAX_AGE_MS: number = 90000;
export const LIVE_FRAME_MAX_AGE_MS: number = 90000;
export const LIVE_CAPTURE_INTERVAL_MS: number = 1000;

export class CloudFrameExpiredError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'CloudFrameExpiredError';
  }
}

/** LLM 返回无效内容(JSON 不合法/被截断/为空)时抛出。
 * 与 CloudFrameExpiredError 同为非致命错误:跳过本帧,任务继续运行。 */
export class BattleLlmError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'BattleLlmError';
  }
}

export function assertCloudFrameFresh(capturedAt: number,
  maxAgeMs: number = CLOUD_FRAME_MAX_AGE_MS): void {
  const age = Date.now() - capturedAt;
  if (!Number.isFinite(capturedAt) || age < -2000 || age > maxAgeMs) {
    throw new CloudFrameExpiredError(`截图超过${maxAgeMs / 1000}秒有效期或时间无效，跳过过期战况`);
  }
}

export function liveRequestBudgetMs(capturedAt: number): number {
  assertCloudFrameFresh(capturedAt, LIVE_FRAME_MAX_AGE_MS);
  const remaining = LIVE_FRAME_MAX_AGE_MS - Math.max(0, Date.now() - capturedAt) - 1000;
  if (remaining <= 0) throw new CloudFrameExpiredError('截图已接近过期，等待最新画面');
  return Math.min(90000, remaining);
}
