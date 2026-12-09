/**
 * Region mapping for the 320x288 Honor of Kings minimap.
 *
 * Loads map_labels.bin (a 320*288 = 92160 byte flat binary where each uint8
 * encodes a region ID) and exposes a pixel-coordinate → region-name query.
 *
 * Region encoding (matching HoK map_obtain.py):
 *   0  invalid       – pixels outside the playable map
 *   1  top_lane      – 上路
 *   2  mid_lane      – 中路
 *   3  bot_lane      – 下路
 *   4  dragon_area   – 龙区
 *   5  crystal_area  – 高地
 *   6  jungle        – 野区
 */

import common from '@ohos.app.ability.common';

export const MAP_W: number = 320;
export const MAP_H: number = 288;

const LABEL_MAP_PATH: string = 'map_labels.bin';

const REGION_NAMES: Map<number, string> = new Map<number, string>([
  [0, 'invalid'],
  [1, 'top_lane'],
  [2, 'mid_lane'],
  [3, 'bot_lane'],
  [4, 'dragon_area'],
  [5, 'crystal_area'],
  [6, 'jungle'],
]);

const EN_TO_CN: Map<string, string> = new Map<string, string>([
  ['top_lane', '上路'],
  ['mid_lane', '中路'],
  ['bot_lane', '下路'],
  ['jungle', '野区'],
  ['dragon_area', '龙区'],
  ['crystal_area', '高地'],
  ['invalid', ''],
]);

let _instance: MapQuery | undefined;

export class MapQuery {
  private data: Uint8Array | undefined;
  private loaded: boolean = false;

  static async getInstance(context: common.UIAbilityContext): Promise<MapQuery> {
    if (!_instance) {
      _instance = new MapQuery();
      await _instance.load(context);
    }
    return _instance;
  }

  static release(): void {
    _instance = undefined;
  }

  private async load(context: common.UIAbilityContext): Promise<void> {
    if (this.loaded) return;
    const raw = await context.resourceManager.getRawFileContent(LABEL_MAP_PATH);
    const total = MAP_W * MAP_H;
    if (raw.byteLength !== total) {
      throw new Error(
        `Label file size mismatch: expected ${total} bytes, got ${raw.byteLength}`
      );
    }
    this.data = new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength);
    this.loaded = true;
  }

  /**
   * Return the English region name for pixel coordinate (x, y).
   * x: 0 ≤ x < 320, y: 0 ≤ y < 288
   */
  query(x: number, y: number): string {
    if (!this.loaded || !this.data) {
      throw new Error('MapQuery not loaded');
    }
    if (x < 0 || x >= MAP_W || y < 0 || y >= MAP_H) {
      return 'invalid';
    }
    const labelId = this.data[y * MAP_W + x];
    return REGION_NAMES.get(labelId) ?? 'invalid';
  }

  /**
   * Return the Chinese region name for pixel coordinate (x, y).
   * Returns empty string for invalid regions.
   */
  queryCN(x: number, y: number): string {
    const en = this.query(x, y);
    return EN_TO_CN.get(en) ?? '';
  }

  /** Clamp coordinate into valid range and query Chinese name. */
  clampAndQueryCN(x: number, y: number): string {
    const cx = Math.max(0, Math.min(MAP_W - 1, Math.floor(x)));
    const cy = Math.max(0, Math.min(MAP_H - 1, Math.floor(y)));
    return this.queryCN(cx, cy);
  }
}