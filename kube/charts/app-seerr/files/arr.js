const fs = require('fs');
const env = process.env;
const file = '/app/config/settings.json';
const seerr = 'http://127.0.0.1:5055/api/v1';
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const servers = [
  { kind: 'sonarr', name: 'Sonarr', host: 'sonarr.sonarr', port: 8989, key: env.SONARR_API_KEY, url: env.SONARR_EXTERNAL_URL, animeFolder: env.SONARR_ANIME_ROOT_FOLDER },
  { kind: 'radarr', name: 'Radarr', host: 'radarr.radarr', port: 7878, key: env.RADARR_API_KEY, url: env.RADARR_EXTERNAL_URL },
];

async function request(base, method, path, key, body) {
  const res = await fetch(base + path, {
    method: method,
    headers: { 'X-Api-Key': key, 'Content-Type': 'application/json', Accept: 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(30000),
  });
  if (!res.ok) throw new Error(method + ' ' + base + path + ': ' + res.status + ' ' + (await res.text()).slice(0, 200));
  const text = await res.text();
  return text ? JSON.parse(text) : undefined;
}

// returns the state of the server: `connected` or `no root folder` (it works once Sonarr or Radarr has one)
async function connect(s) {
  const settings = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : {};
  const seerrKey = (settings.main || {}).apiKey;
  if (!seerrKey) throw new Error('seerr has no API key yet');
  const arr = (path) => request('http://' + s.host + ':' + s.port + '/api/v3', 'GET', path, s.key);
  const profiles = await arr('/qualityprofile');
  const folders = await arr('/rootfolder');
  if (profiles.length === 0) throw new Error('no quality profile');

  const existing = (await request(seerr, 'GET', '/settings/' + s.kind, seerrKey)).find((e) => e.hostname === s.host && !e.is4k);
  const kept = existing || {};
  const { id, ...keptFields } = kept; // the id is read only in the body of the requests
  // what was chosen in the UI stays while it exists, the defaults are used otherwise
  const profile = profiles.find((p) => p.id === kept.activeProfileId) || profiles.find((p) => p.name === 'HD-1080p') || profiles[0];
  const folder = folders.find((f) => f.path === kept.activeDirectory) || folders[0];
  // Sonarr only: the requests of animes go to their own root folder (the one of seerr, when it was chosen in the UI and still exists)
  const animeFolder = s.animeFolder && (folders.find((f) => f.path === kept.activeAnimeDirectory) || folders.find((f) => f.path === s.animeFolder));
  const defaults = s.kind === 'sonarr'
    ? { seriesType: 'standard', animeSeriesType: 'anime', enableSeasonFolders: true, monitorNewItems: 'all' }
    : { minimumAvailability: 'released' };
  const wanted = Object.assign({ tags: [], overrideRule: [], preventSearch: false, tagRequests: false }, defaults, keptFields, {
    name: s.name,
    hostname: s.host,
    port: s.port,
    apiKey: s.key,
    useSsl: false,
    baseUrl: '',
    externalUrl: s.url,
    is4k: false,
    isDefault: true,
    syncEnabled: true, // the library is scanned: what is available is shown
    activeProfileId: profile.id,
    activeProfileName: profile.name,
    activeDirectory: folder ? folder.path : '',
    ...(animeFolder ? { activeAnimeDirectory: animeFolder.path } : {}),
  });

  if (!existing) {
    await request(seerr, 'POST', '/settings/' + s.kind, seerrKey, wanted);
  } else if (!Object.keys(wanted).every((k) => JSON.stringify(wanted[k]) === JSON.stringify(existing[k]))) {
    await request(seerr, 'PUT', '/settings/' + s.kind + '/' + existing.id, seerrKey, wanted);
  }
  return folder ? 'connected' : 'no root folder';
}

(async () => {
  const last = new Map();
  for (;;) {
    let delay = 600000;
    for (const s of servers) {
      let state;
      try {
        state = await connect(s);
        if (state !== 'connected') delay = Math.min(delay, 300000);
      } catch (e) {
        state = 'not connected: ' + e.message;
        delay = Math.min(delay, 30000);
      }
      if (last.get(s.kind) !== state) console.log(s.name + ': ' + state);
      last.set(s.kind, state);
    }
    await sleep(delay);
  }
})();
