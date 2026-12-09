export const DEFAULT_SPEECH_RATE: number = 1.08;
export const SPEECH_PREVIEW: string = '下路敌人抱团，先往塔下靠。';

export function savedSpeechRate(value: number): number {
  return [1.0, 1.08, 1.18].indexOf(value) >= 0 ? value : DEFAULT_SPEECH_RATE;
}

export function spokenBriefing(text: string): string {
  let result = text.trim().replace(/[,;；:：、]+/g, '，').replace(/[.!！?？]+/g, '。')
    .replace(/\s+/g, '').replace(/，+/g, '，').replace(/。+/g, '。')
    .replace(/^，|，(?=。)|[，。]+$/g, '');
  const numerals: string[] = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九', '十'];
  result = result.replace(/\d+(?=人|名|个)/g, (digits: string): string => {
    const count = Number(digits);
    return count <= 10 ? numerals[count] : digits;
  });
  return result + (result.length < 32 ? '。' : '');
}

const CHINESE_DIGITS: string[] = ['零', '一', '二', '三', '四', '五', '六', '七', '八', '九'];

function chineseInteger(value: number): string {
  if (value <= 0) return '零';
  if (value < 10) return CHINESE_DIGITS[value];
  if (value < 20) return '十' + (value % 10 ? CHINESE_DIGITS[value % 10] : '');
  if (value < 100) return CHINESE_DIGITS[Math.floor(value / 10)] + '十' + (value % 10 ? CHINESE_DIGITS[value % 10] : '');
  const hundreds = Math.floor(value / 100);
  const rest = value % 100;
  return CHINESE_DIGITS[hundreds] + '百' + (rest ? (rest < 10 ? '零' : '') + chineseInteger(rest) : '');
}

/** 推理模式名转 TTS 可读中文:NPU → 恩批优(音译),PIM → 存算,云端系 → 云端。 */
export function spokenModeName(mode: string): string {
  if (mode === 'npu') return '恩批优';
  if (mode === 'pim') return '存算';
  return '云端';
}

/** 时延转中文口语:2350ms → "二点三秒",3000ms → "三秒"。 */
export function spokenLatency(ms: number): string {
  if (!Number.isFinite(ms) || ms < 0) return '';
  const parts = (ms / 1000).toFixed(1).split('.');
  const whole = chineseInteger(Number(parts[0]));
  const decimal = parts.length > 1 ? Number(parts[1]) : 0;
  if (!decimal) return `${whole}秒`;
  return `${whole}点${CHINESE_DIGITS[decimal]}秒`;
}

export function quietBriefing(text: string): boolean {
  const key = text.replace(/[，。\s]/g, '');
  return ['小地图暂无明确动向', '画面不清暂不判断'].indexOf(key) >= 0;
}

interface SpokenReminder {
  text: string;
  at: number;
}

export class BattleBriefingGate {
  private recent: SpokenReminder[] = [];

  reset(): void {
    this.recent = [];
  }

  shouldSpeak(text: string, now: number): boolean {
    if (quietBriefing(text)) return false;
    this.recent = this.recent.filter((item: SpokenReminder) => now >= item.at && now - item.at < 20000);
    return !this.recent.some((item: SpokenReminder) => item.text === text);
  }

  didSpeak(text: string, now: number): void {
    this.recent.push({ text: text, at: now });
    if (this.recent.length > 20) this.recent.shift();
  }
}
