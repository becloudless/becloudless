const fs = require('fs');
const env = process.env;
const file = '/app/config/settings.json';
const marker = '/app/config/.admin-created';
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const header = (token) =>
  'MediaBrowser Client="Seerr", Device="Seerr", DeviceId="seerr-configure", Version="1.0"' +
  (token ? ', Token="' + token + '"' : '');

async function jellyfin(method, path, body, token) {
  const res = await fetch(env.JELLYFIN_URL + path, {
    method: method,
    headers: { Authorization: header(token), 'Content-Type': 'application/json', Accept: 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(15000),
  });
  if (!res.ok) throw new Error(method + ' ' + path + ': ' + res.status);
  const text = await res.text();
  return text ? JSON.parse(text) : undefined;
}

async function configureJellyfin(settings) {
  let info;
  for (let i = 0; i < 60 && !(info && info.StartupWizardCompleted); i++) { // 5 minutes
    try {
      info = await jellyfin('GET', '/System/Info/Public');
      if (info.StartupWizardCompleted) break;
      console.log('waiting for the setup wizard of jellyfin');
    } catch (e) {
      console.log('waiting for jellyfin: ' + e.message);
    }
    await sleep(5000);
  }
  if (!info || !info.StartupWizardCompleted) {
    console.log('jellyfin is not ready, its settings are left as they are');
    return;
  }

  const login = await jellyfin('POST', '/Users/AuthenticateByName', { Username: env.JELLYFIN_USER, Pw: env.JELLYFIN_PASSWORD });
  const keys = async () => (await jellyfin('GET', '/Auth/Keys', undefined, login.AccessToken)).Items.filter((k) => k.AppName === 'Seerr');
  let found = await keys();
  if (found.length === 0) {
    await jellyfin('POST', '/Auth/Keys?App=Seerr', undefined, login.AccessToken);
    found = await keys();
  }
  const apiKey = found[found.length - 1].AccessToken;

  const known = new Map((((settings.jellyfin || {}).libraries) || []).map((l) => [l.id, l]));
  const excluded = ['music', 'books', 'musicvideos', 'homevideos', 'boxsets'];
  const folders = await jellyfin('GET', '/Library/MediaFolders', undefined, apiKey);
  const libraries = folders.Items
    .filter((f) => f.Type === 'CollectionFolder' && !excluded.includes(f.CollectionType))
    .map((f) => ({
      id: f.Id,
      name: f.Name,
      type: f.CollectionType === 'movies' ? 'movie' : 'show',
      enabled: known.has(f.Id) ? known.get(f.Id).enabled : true,
    }));

  // The first login (`admin.js`) gives the address itself and seerr refuses it when it is already set: it stays empty
  // until the administrator is created (an existing seerr already has its address).
  const keepIp = fs.existsSync(marker) || !!(settings.jellyfin && settings.jellyfin.ip);
  settings.main.mediaServerType = 2; // jellyfin
  settings.jellyfin = Object.assign({}, settings.jellyfin, {
    name: info.ServerName,
    ip: keepIp ? env.JELLYFIN_HOST : '',
    port: Number(env.JELLYFIN_PORT),
    useSsl: false,
    urlBase: '',
    externalHostname: env.JELLYFIN_EXTERNAL_URL,
    serverId: info.Id,
    apiKey: apiKey,
    libraries: libraries,
  });
  settings.public = Object.assign({}, settings.public, { initialized: true }); // no setup wizard
  console.log('jellyfin configured, ' + libraries.length + ' libraries');
}

(async () => {
  const settings = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : {};
  settings.main = settings.main || {};
  // the values the settings migrations of seerr set when they are missing
  if (settings.main.discoverRegion === undefined) settings.main.discoverRegion = '';
  if (settings.main.streamingRegion === undefined) settings.main.streamingRegion = '';

  try {
    await configureJellyfin(settings);
  } catch (e) {
    console.log('jellyfin is not configured: ' + e.message);
  }

  settings.main.oidcLogin = true;
  // Only the SSO login is left once the administrator exists (`admin.js` needs the jellyfin login to create it, and
  // turns the others off right after). No password, no jellyfin login, and no new user from jellyfin (quick connect).
  if (fs.existsSync(marker)) {
    settings.main.localLogin = false;
    settings.main.mediaServerLogin = false;
    settings.main.newPlexLogin = false;
  }
  settings.main.applicationUrl = env.APP_URL; // the redirect uri of the login
  settings.network = settings.network || {};
  settings.network.trustProxy = true; // behind the gateway
  settings.oidc = {
    providers: [{
      slug: 'authelia',
      name: 'Authelia',
      issuerUrl: env.ISSUER_URL,
      clientId: env.CLIENT_ID,
      clientSecret: env.CLIENT_SECRET,
      scopes: 'openid profile email',
      newUserLogin: true,
    }],
  };

  fs.writeFileSync(file + '.tmp', JSON.stringify(settings, null, 1));
  fs.renameSync(file + '.tmp', file);
})().catch((e) => {
  console.error(e);
  process.exit(1);
});
