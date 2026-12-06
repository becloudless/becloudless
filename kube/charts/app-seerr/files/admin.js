const fs = require('fs');
const env = process.env;
const marker = '/app/config/.admin-created';
const api = 'http://127.0.0.1:5055/api/v1';
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const idle = () => setInterval(() => {}, 1 << 30); // the container has to keep running

(async () => {
  if (fs.existsSync(marker)) return idle();
  for (let i = 0; i < 120; i++) { // 10 minutes
    try {
      const res = await fetch(api + '/settings/public', { signal: AbortSignal.timeout(10000) });
      if (res.ok) {
        const pub = await res.json();
        if (!pub.initialized || pub.mediaServerType !== 2) {
          console.log('seerr is not configured with jellyfin, no administrator to create');
          return idle();
        }
        const signIn = (extra) => fetch(api + '/auth/jellyfin', {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify(Object.assign({ username: env.JELLYFIN_USER, password: env.JELLYFIN_PASSWORD, email: env.ADMIN_EMAIL, serverType: 2 }, extra)),
          signal: AbortSignal.timeout(30000),
        });
        // seerr takes the address of jellyfin from the first login, and refuses it when it already has one (existing install)
        let login = await signIn({ hostname: env.JELLYFIN_HOST, port: 8096, useSsl: false, urlBase: '' });
        if (!login.ok) login = await signIn({});
        if (login.ok) {
          fs.writeFileSync(marker, new Date().toISOString());
          // turns the other logins off now (`configure.js` does it at each start from now on)
          const cookie = (login.headers.getSetCookie() || []).map((c) => c.split(';')[0]).join('; ');
          const off = await fetch(api + '/settings/main', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json', Cookie: cookie },
            body: JSON.stringify({ localLogin: false, mediaServerLogin: false, newPlexLogin: false }),
            signal: AbortSignal.timeout(30000),
          });
          console.log('administrator created, the other logins are turned off: ' + off.status);
          return idle();
        }
        console.log('administrator not created: ' + login.status + ' ' + (await login.text()));
      }
    } catch (e) {
      console.log('waiting for seerr: ' + e.message);
    }
    await sleep(5000);
  }
  idle();
})();
