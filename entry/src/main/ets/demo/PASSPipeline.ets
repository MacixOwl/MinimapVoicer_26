/**
 * Process LLM JSON output from the vision model and classify the game
 * state through a series of PASS checks (PASS1 → PASS6).
 *
 * Translated from HoK scripts/locate/mobi_json_handler.py
 *
 * The first matching PASS short-circuits; later passes are skipped.
 */

import { MapQuery, MAP_W, MAP_H } from './MapQuery';

// ── message constants ────────────────────────────────────────────────────

export const PASS1_EMPTY_MINIMAP_MSG = '小地图为空';
export const PASS2_TOWER_ATTACKING_MSG = 'xxx防御塔正在遭受攻击';
export const PASS3_ENEMY_DISAPPEARED_MSG = '敌人消失，可能在打龙';
export const PASS4_TEAM_FIGHT_MSG = 'xxx爆发团战';
export const PASS5_ENEMY_CLUSTER_MSG = '敌人聚集在xxx';
export const PASS6_ENEMY_APPEARED_MSG = '敌人出现在xxx';

// ── clustering thresholds ────────────────────────────────────────────────

const CLUSTER_DISTANCE = 50;
const CLUSTER_MIN_SIZE = 3;
const TEAMMATE_NEARBY_DISTANCE = 60;

// Only these regions can host defence turrets
const TURRET_REGIONS = new Set<string>(['top_lane', 'mid_lane', 'bot_lane', 'crystal_area']);

// ── coordinate helpers ───────────────────────────────────────────────────

function clampCoord(coord: number[]): number[] {
  const x = Math.max(0, Math.min(MAP_W - 1, Math.floor(coord[0])));
  const y = Math.max(0, Math.min(MAP_H - 1, Math.floor(coord[1])));
  return [x, y];
}

function euclidean(a: number[], b: number[]): number {
  return Math.hypot(a[0] - b[0], a[1] - b[1]);
}

// ── clustering ───────────────────────────────────────────────────────────

function buildAdjacency(points: number[][], maxDist: number): number[][] {
  const n = points.length;
  const adj: number[][] = [];
  for (let i = 0; i < n; i++) {
    adj[i] = [];
  }
  for (let i = 0; i < n; i++) {
    for (let j = i + 1; j < n; j++) {
      if (euclidean(points[i], points[j]) <= maxDist) {
        adj[i].push(j);
        adj[j].push(i);
      }
    }
  }
  return adj;
}

function findClusters(points: number[][], maxDist: number = CLUSTER_DISTANCE): number[][][] {
  const n = points.length;
  if (n === 0) {
    return [];
  }

  const adj: number[][] = buildAdjacency(points, maxDist);
  const visited: boolean[] = new Array<boolean>(n);
  for (let i = 0; i < n; i++) {
    visited[i] = false;
  }
  const clusters: number[][][] = [];

  for (let i = 0; i < n; i++) {
    if (visited[i]) {
      continue;
    }
    const stack: number[] = [i];
    visited[i] = true;
    const comp: number[][] = [];
    while (stack.length > 0) {
      const v: number = stack[stack.length - 1];
      stack.pop();
      comp.push(points[v]);
      const neighbors: number[] = adj[v];
      for (let k = 0; k < neighbors.length; k++) {
        const nb: number = neighbors[k];
        if (!visited[nb]) {
          visited[nb] = true;
          stack.push(nb);
        }
      }
    }
    clusters.push(comp);
  }

  return clusters;
}

function clusterCentroid(cluster: number[][]): number[] {
  let sx = 0;
  let sy = 0;
  for (let i = 0; i < cluster.length; i++) {
    sx += cluster[i][0];
    sy += cluster[i][1];
  }
  const n = cluster.length;
  return [Math.floor(sx / n), Math.floor(sy / n)];
}

// ── region name helpers ──────────────────────────────────────────────────

function coordsToRegionSet(coords: number[][], mapQuery: MapQuery): string[] {
  const regions = new Set<string>();
  for (let i = 0; i < coords.length; i++) {
    const cn = mapQuery.clampAndQueryCN(coords[i][0], coords[i][1]);
    if (cn.length > 0) {
      regions.add(cn);
    }
  }
  const order: string[] = ['上路', '中路', '下路', '野区', '龙区', '高地'];
  const result: string[] = [];
  for (let i = 0; i < order.length; i++) {
    if (regions.has(order[i])) {
      result.push(order[i]);
    }
  }
  return result;
}

// ── data interface ───────────────────────────────────────────────────────

export interface LLMOutput {
  enemyLocations: number[][];
  allyLocations: number[][];
  UnderAttackLocations: number[][];
}

// ── pass handlers ────────────────────────────────────────────────────────

function pass1Empty(data: LLMOutput): string {
  if (!data.enemyLocations.length && !data.allyLocations.length &&
    !data.UnderAttackLocations.length) {
    return PASS1_EMPTY_MINIMAP_MSG;
  }
  return '';
}

function pass2TowerAttacking(data: LLMOutput, mapQuery: MapQuery): string {
  const points: number[][] = data.UnderAttackLocations;
  if (!points.length) {
    return '';
  }

  const turretPoints: number[][] = [];
  for (let i = 0; i < points.length; i++) {
    const clamped: number[] = clampCoord(points[i]);
    const x: number = clamped[0];
    const y: number = clamped[1];
    if (TURRET_REGIONS.has(mapQuery.query(x, y))) {
      turretPoints.push(points[i]);
    }
  }
  if (!turretPoints.length) {
    return '';
  }

  const regions: string[] = coordsToRegionSet(turretPoints, mapQuery);
  if (!regions.length) {
    return '';
  }

  return PASS2_TOWER_ATTACKING_MSG.replace('xxx', regions.join('、'));
}

function pass3EnemyDisappeared(data: LLMOutput): string {
  if (!data.enemyLocations.length && data.allyLocations.length) {
    return PASS3_ENEMY_DISAPPEARED_MSG;
  }
  return '';
}

function pass4TeamFight(data: LLMOutput, mapQuery: MapQuery): string {
  const enemies: number[][] = data.enemyLocations;
  const partners: number[][] = data.allyLocations;

  if (enemies.length < CLUSTER_MIN_SIZE) {
    return '';
  }

  const enemyPts: number[][] = [];
  const partnerPts: number[][] = [];
  for (let i = 0; i < enemies.length; i++) {
    enemyPts.push(clampCoord(enemies[i]));
  }
  for (let i = 0; i < partners.length; i++) {
    partnerPts.push(clampCoord(partners[i]));
  }

  const clusters: number[][][] = findClusters(enemyPts);
  const largeClusters: number[][][] = [];
  for (let i = 0; i < clusters.length; i++) {
    if (clusters[i].length >= CLUSTER_MIN_SIZE) {
      largeClusters.push(clusters[i]);
    }
  }
  if (!largeClusters.length) {
    return '';
  }

  for (let i = 0; i < largeClusters.length; i++) {
    const centroid: number[] = clusterCentroid(largeClusters[i]);
    let hasTeammate = false;
    for (let k = 0; k < partnerPts.length; k++) {
      if (euclidean(centroid, partnerPts[k]) <= TEAMMATE_NEARBY_DISTANCE) {
        hasTeammate = true;
        break;
      }
    }
    if (hasTeammate) {
      const region: string = mapQuery.clampAndQueryCN(centroid[0], centroid[1]);
      if (region.length === 0) {
        continue;
      }
      return PASS4_TEAM_FIGHT_MSG.replace('xxx', region);
    }
  }

  return '';
}

function pass5EnemyCluster(data: LLMOutput, mapQuery: MapQuery): string {
  const enemies: number[][] = data.enemyLocations;
  const partners: number[][] = data.allyLocations;

  if (enemies.length < CLUSTER_MIN_SIZE) {
    return '';
  }

  const enemyPts: number[][] = [];
  const partnerPts: number[][] = [];
  for (let i = 0; i < enemies.length; i++) {
    enemyPts.push(clampCoord(enemies[i]));
  }
  for (let i = 0; i < partners.length; i++) {
    partnerPts.push(clampCoord(partners[i]));
  }

  const clusters: number[][][] = findClusters(enemyPts);
  const largeClusters: number[][][] = [];
  for (let i = 0; i < clusters.length; i++) {
    if (clusters[i].length >= CLUSTER_MIN_SIZE) {
      largeClusters.push(clusters[i]);
    }
  }
  if (!largeClusters.length) {
    return '';
  }

  for (let i = 0; i < largeClusters.length; i++) {
    const centroid: number[] = clusterCentroid(largeClusters[i]);
    let hasTeammate = false;
    for (let k = 0; k < partnerPts.length; k++) {
      if (euclidean(centroid, partnerPts[k]) <= TEAMMATE_NEARBY_DISTANCE) {
        hasTeammate = true;
        break;
      }
    }
    if (!hasTeammate) {
      const region: string = mapQuery.clampAndQueryCN(centroid[0], centroid[1]);
      if (region.length === 0) {
        continue;
      }
      return PASS5_ENEMY_CLUSTER_MSG.replace('xxx', region);
    }
  }

  return '';
}

function pass6EnemyAppeared(data: LLMOutput, mapQuery: MapQuery): string {
  const enemies: number[][] = data.enemyLocations;
  if (!enemies.length) {
    return PASS6_ENEMY_APPEARED_MSG.replace('xxx', '未知区域');
  }
  const regions: string[] = coordsToRegionSet(enemies, mapQuery);
  if (!regions.length) {
    return PASS6_ENEMY_APPEARED_MSG.replace('xxx', '未知区域');
  }
  return PASS6_ENEMY_APPEARED_MSG.replace('xxx', regions.join('、'));
}

// ── pass name helper ─────────────────────────────────────────────────────

export function getPassName(result: string): string {
  if (result === PASS1_EMPTY_MINIMAP_MSG) return 'PASS1';
  if (result === PASS3_ENEMY_DISAPPEARED_MSG) return 'PASS3';
  const pass2Suffix: string = PASS2_TOWER_ATTACKING_MSG.split('xxx')[1];
  if (result.endsWith(pass2Suffix)) return 'PASS2';
  const pass4Suffix: string = PASS4_TEAM_FIGHT_MSG.split('xxx')[1];
  if (result.endsWith(pass4Suffix)) return 'PASS4';
  const pass5Prefix: string = PASS5_ENEMY_CLUSTER_MSG.split('xxx')[0];
  if (result.startsWith(pass5Prefix)) return 'PASS5';
  const pass6Prefix: string = PASS6_ENEMY_APPEARED_MSG.split('xxx')[0];
  if (result.startsWith(pass6Prefix)) return 'PASS6';
  return 'PASS6';
}

// ── pipeline ─────────────────────────────────────────────────────────────

class PassHandler {
  fn: (data: LLMOutput, mapQuery: MapQuery) => string;
  constructor(fn: (data: LLMOutput, mapQuery: MapQuery) => string) {
    this.fn = fn;
  }
  invoke(data: LLMOutput, mapQuery: MapQuery): string {
    return this.fn(data, mapQuery);
  }
}

class PassEntry {
  name: string;
  handler: PassHandler;
  constructor(name: string, handler: PassHandler) {
    this.name = name;
    this.handler = handler;
  }
}

function buildPasses(): PassEntry[] {
  const passes: PassEntry[] = [];
  passes.push(new PassEntry('PASS1', new PassHandler(pass1Empty)));
  passes.push(new PassEntry('PASS2', new PassHandler(pass2TowerAttacking)));
  passes.push(new PassEntry('PASS3', new PassHandler(pass3EnemyDisappeared)));
  passes.push(new PassEntry('PASS4', new PassHandler(pass4TeamFight)));
  passes.push(new PassEntry('PASS5', new PassHandler(pass5EnemyCluster)));
  passes.push(new PassEntry('PASS6', new PassHandler(pass6EnemyAppeared)));
  return passes;
}

const PASSES: PassEntry[] = buildPasses();

// ── JSON parsing helpers (no dynamic property access) ────────────────────

interface RawLLMJson {
  enemyLocations?: Object;
  allyLocations?: Object;
  UnderAttackLocations?: Object;
}

export function parseLLMOutput(rawJson: string): LLMOutput {
  let raw: string = rawJson.trim();
  if (raw.startsWith('```')) {
    raw = raw.replace(/^`+/, '');
    if (raw.startsWith('json\n')) {
      raw = raw.substring(5);
    }
    if (raw.endsWith('```')) {
      raw = raw.substring(0, raw.length - 3);
    }
    raw = raw.trim();
  }

  let data: RawLLMJson;
  try {
    data = JSON.parse(raw) as RawLLMJson;
  } catch (_e) {
    throw new Error('LLM output is not valid JSON');
  }

  if (typeof data !== 'object' || data === null || Array.isArray(data)) {
    throw new Error('LLM output must be a JSON object');
  }

  const llmData: LLMOutput = {
    enemyLocations: extractCoords(data.enemyLocations, 'enemyLocations'),
    allyLocations: extractCoords(data.allyLocations, 'allyLocations'),
    UnderAttackLocations: extractCoords(data.UnderAttackLocations, 'UnderAttackLocations'),
  };

  return llmData;
}

function extractCoords(val: Object | undefined, fieldName: string): number[][] {
  if (val === undefined || val === null) {
    return [];
  }
  if (Array.isArray(val)) {
    const arr: Object[] = val as Object[];
    const result: number[][] = [];
    for (let i = 0; i < arr.length; i++) {
      if (Array.isArray(arr[i])) {
        const inner: Object[] = arr[i] as Object[];
        if (inner.length >= 2) {
          result.push([Number(inner[0]), Number(inner[1])]);
        }
      }
    }
    return result;
  }
  throw new Error(`'${fieldName}' must be a list`);
}

/**
 * Parse a JSON string from the LLM and run it through the PASS pipeline.
 */
export function handleJson(rawJson: string, mapQuery: MapQuery): string {
  const llmData: LLMOutput = parseLLMOutput(rawJson);

  for (let i = 0; i < PASSES.length; i++) {
    const result: string = PASSES[i].handler.invoke(llmData, mapQuery);
    if (result.length > 0) {
      return result;
    }
  }

  // Should never reach here (PASS6 always returns something)
  return PASS6_ENEMY_APPEARED_MSG.replace('xxx', '未知区域');
}