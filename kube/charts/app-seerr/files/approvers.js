const fs = require('fs');
const env = process.env;
const file = '/app/config/settings.json';
const seerr = 'http://127.0.0.1:5055/api/v1';
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

const ADMIN = 2;
const MANAGE_REQUESTS = 16;

async function call(method, url, headers, body) {
  const res = await fetch(url, {
    method: method,
    headers: Object.assign({ 'Content-Type': 'application/json', Accept: 'application/json' }, headers),
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(30000),
  });
  if (!res.ok) throw new Error(method + ' ' + url + ': ' + res.status + ' ' + (await res.text()).slice(0, 200));
  const text = await res.text();
  return text ? JSON.parse(text) : undefined;
}

// the ids of the members of the group, it fails when lldap does not answer or when the group does not exist (nothing is changed then)
async function members() {
  const login = await call('POST', env.LLDAP_URL + '/auth/simple/login', {}, { username: env.LLDAP_USERNAME, password: env.LLDAP_PASSWORD });
  const res = await call('POST', env.LLDAP_URL + '/api/graphql', { Authorization: 'Bearer ' + login.token }, {
    query: 'query { groups { displayName users { id } } }',
  });
  if (!res || !res.data || !res.data.groups) throw new Error('lldap: no groups in the answer');
  const group = res.data.groups.find((g) => g.displayName === env.APPROVER_GROUP);
  if (!group) throw new Error('lldap: the group ' + env.APPROVER_GROUP + ' does not exist');
  return new Set(group.users.map((u) => u.id.toLowerCase()));
}

// gives or takes `MANAGE_REQUESTS` (only this bit) of the users, returns what it changed
async function sync() {
  const settings = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, 'utf8')) : {};
  const key = (settings.main || {}).apiKey;
  if (!key) throw new Error('seerr has no API key yet');
  const approvers = await members();
  const headers = { 'X-Api-Key': key };

  const changes = [];
  const users = (await call('GET', seerr + '/user?take=1000&skip=0', headers)).results;
  for (const u of users) {
    if (!u.username || (u.permissions & ADMIN) !== 0) continue; // the administrators are not touched
    const wanted = approvers.has(u.username.toLowerCase());
    if (wanted === ((u.permissions & MANAGE_REQUESTS) !== 0)) continue;
    const permissions = wanted ? u.permissions | MANAGE_REQUESTS : u.permissions & ~MANAGE_REQUESTS;
    await call('POST', seerr + '/user/' + u.id + '/settings/permissions', headers, { permissions: permissions });
    changes.push((wanted ? '+' : '-') + u.username);
  }
  return changes;
}

(async () => {
  let last;
  for (;;) {
    let delay = 60000;
    let state;
    try {
      const changes = await sync();
      state = 'synced';
      if (changes.length > 0) console.log('approvers changed: ' + changes.join(' '));
    } catch (e) {
      state = 'not synced: ' + e.message;
      delay = 30000;
    }
    if (last !== state) console.log(state);
    last = state;
    await sleep(delay);
  }
})();
