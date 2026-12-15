// Лабораторна 2, завдання 2 — сценарій навантаження "мало записів — багато читань".
//
// Кожен віртуальний користувач (VU) за одну ітерацію:
//   1 запис:  POST /schedules            (створює "пост" — розклад годування)
//   9 читань: 4 x GET /schedules         (список останніх розкладів — найгарячіше читання)
//             1 x GET /schedules/{newId} (щойно створений розклад)
//             2 x GET /schedules/{id}    (випадковий з наперед створених)
//             2 x GET /pets/{petId}      (дані "автора" — улюбленця)
//
// Фази: розгін до VUS за 2 хв -> утримання 5 хв -> спад за 2 хв (разом 9 хв).
//
// Запуск (одна команда):
//   k6 run -e BASE_URL=http://<alb_dns_name> -e TAG=cache-on loadtest/script.js
// Параметри (необов'язкові): VUS (за замовч. 150), RAMP=2m, HOLD=5m, DOWN=2m

import http from 'k6/http';
import { check, sleep } from 'k6';
import { Rate, Counter } from 'k6/metrics';

const BASE_URL = (__ENV.BASE_URL || 'http://localhost:8000').replace(/\/$/, '');
const VUS = parseInt(__ENV.VUS || '150', 10);
const TAG = __ENV.TAG || 'run';

export const options = {
  scenarios: {
    read_heavy: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: __ENV.RAMP || '2m', target: VUS }, // розгін
        { duration: __ENV.HOLD || '5m', target: VUS }, // утримання
        { duration: __ENV.DOWN || '2m', target: 0 },   // спад
      ],
      gracefulRampDown: '30s',
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.01'],
    'http_req_duration{kind:read}': ['p(95)<1000'],
  },
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
};

const cacheHit = new Rate('cache_hit');
const writes = new Counter('writes');
const reads = new Counter('reads');

const JSON_HEADERS = { headers: { 'Content-Type': 'application/json' } };

function pad(n) { return n < 10 ? `0${n}` : `${n}`; }
function randomTime() { return `${pad(Math.floor(Math.random() * 24))}:${pad(Math.floor(Math.random() * 60))}`; }
function pick(arr) { return arr[Math.floor(Math.random() * arr.length)]; }
function think() { sleep(0.3 + Math.random() * 0.4); } // 0.3–0.7 с між діями

function read(url, name) {
  const res = http.get(url, { tags: { name, kind: 'read' } });
  check(res, { [`${name} 200`]: (r) => r.status === 200 });
  reads.add(1);
  const xc = res.headers['X-Cache'];
  if (xc === 'HIT' || xc === 'MISS') cacheHit.add(xc === 'HIT');
  return res;
}

function dbStats() {
  const res = http.get(`${BASE_URL}/stats`, { tags: { name: 'stats', kind: 'service' } });
  return res.status === 200 ? res.json() : null;
}

// Підготовка: 20 улюбленців і 20 розкладів, щоб читання було з чого робити
export function setup() {
  const health = http.get(`${BASE_URL}/health`);
  if (health.status !== 200) throw new Error(`Service is not healthy: ${health.status}`);

  const petIds = [];
  for (let i = 0; i < 20; i++) {
    const r = http.post(`${BASE_URL}/pets`, JSON.stringify({ name: `pet-${i}`, species: i % 2 ? 'dog' : 'cat' }), JSON_HEADERS);
    if (r.status === 201) petIds.push(r.json('id'));
  }
  const scheduleIds = [];
  for (let i = 0; i < 20; i++) {
    const r = http.post(`${BASE_URL}/schedules`,
      JSON.stringify({ time: randomTime(), portion_size: 50, pet_id: pick(petIds) }), JSON_HEADERS);
    if (r.status === 201) scheduleIds.push(r.json('id'));
  }
  return { petIds, scheduleIds, statsBefore: dbStats(), startedAt: new Date().toISOString() };
}

export default function (data) {
  const petId = pick(data.petIds);

  // 1 запис
  const created = http.post(`${BASE_URL}/schedules`,
    JSON.stringify({ time: randomTime(), portion_size: 10 + Math.floor(Math.random() * 90), pet_id: petId }),
    Object.assign({ tags: { name: 'POST /schedules', kind: 'write' } }, JSON_HEADERS));
  check(created, { 'POST /schedules 201': (r) => r.status === 201 });
  writes.add(1);
  const newId = created.status === 201 ? created.json('id') : pick(data.scheduleIds);
  think();

  // 9 читань
  read(`${BASE_URL}/schedules`, 'GET /schedules'); think();
  read(`${BASE_URL}/schedules/${newId}`, 'GET /schedules/{id}'); think();
  read(`${BASE_URL}/pets/${petId}`, 'GET /pets/{id}'); think();
  read(`${BASE_URL}/schedules`, 'GET /schedules'); think();
  read(`${BASE_URL}/schedules/${pick(data.scheduleIds)}`, 'GET /schedules/{id}'); think();
  read(`${BASE_URL}/schedules`, 'GET /schedules'); think();
  read(`${BASE_URL}/pets/${pick(data.petIds)}`, 'GET /pets/{id}'); think();
  read(`${BASE_URL}/schedules/${pick(data.scheduleIds)}`, 'GET /schedules/{id}'); think();
  read(`${BASE_URL}/schedules`, 'GET /schedules'); think();
}

export function teardown(data) {
  const after = dbStats();
  const b = data.statsBefore && data.statsBefore.postgres;
  const a = after && after.postgres;
  if (a && b) {
    console.log(`[${TAG}] Postgres за час тесту: transactions=${a.xact_commit - b.xact_commit}, ` +
      `tuples_returned=${a.tup_returned - b.tup_returned}, tuples_fetched=${a.tup_fetched - b.tup_fetched}, ` +
      `tuples_inserted=${a.tup_inserted - b.tup_inserted}`);
  }
  console.log(`[${TAG}] Тест почався: ${data.startedAt}, закінчився: ${new Date().toISOString()}`);
}

// Короткий звіт: кількість запитів, частка помилок, p50/p95/p99, RPS, cache hit rate
export function handleSummary(data) {
  const m = data.metrics;
  const d = m.http_req_duration.values;
  const fmt = (v) => (v === undefined ? '-' : v.toFixed(1));
  const report = {
    tag: TAG,
    base_url: BASE_URL,
    max_vus: VUS,
    requests_total: m.http_reqs.values.count,
    rps_avg: m.http_reqs.values.rate,
    error_rate: m.http_req_failed.values.rate,
    writes: m.writes ? m.writes.values.count : 0,
    reads: m.reads ? m.reads.values.count : 0,
    latency_ms: { p50: d.med, p95: d['p(95)'], p99: d['p(99)'], avg: d.avg, max: d.max },
    cache_hit_rate: m.cache_hit ? m.cache_hit.values.rate : null,
  };
  const text = `
==================== ЗВІТ (${TAG}) ====================
Запитів усього:     ${report.requests_total}  (записів ${report.writes}, читань ${report.reads})
Середній RPS:       ${report.rps_avg.toFixed(1)}
Частка помилок:     ${(report.error_rate * 100).toFixed(2)} %
Затримка, мс:       p50=${fmt(d.med)}  p95=${fmt(d['p(95)'])}  p99=${fmt(d['p(99)'])}  max=${fmt(d.max)}
Cache hit rate:     ${report.cache_hit_rate === null ? '-' : (report.cache_hit_rate * 100).toFixed(1) + ' %'}
=======================================================
`;
  return {
    stdout: text,
    [`loadtest/results/summary-${TAG}.json`]: JSON.stringify(report, null, 2),
    [`loadtest/results/raw-${TAG}.json`]: JSON.stringify(data, null, 2),
  };
}
