// The server keeps the capabilities of the devices (remote control, "cast to") in memory, and jellyfin-web sends them only when
// it signs in: after a restart of the server, a client which reconnects can not be controlled anymore until it is reloaded.
// Sends the last capabilities again each time the websocket opens. To be loaded before the bundles of jellyfin-web.
(() => {
  const originalFetch = window.fetch;
  let capabilities;

  window.fetch = function (input, init) {
    if (String(input?.url ?? input).includes('/Sessions/Capabilities/Full')) {
      capabilities = [input, init];
    }
    return originalFetch.apply(this, arguments);
  };

  let latest = 0;

  // a starting server accepts the websocket while its API still answers 503
  async function send() {
    const id = ++latest;
    for (let attempt = 0; attempt < 60 && id === latest; attempt++) {
      try {
        if ((await originalFetch(...capabilities)).status < 500) {
          return;
        }
      } catch (error) {
        console.warn('failed to send the capabilities again', error);
      }
      await new Promise((resolve) => setTimeout(resolve, 5000));
    }
  }

  window.WebSocket = class extends window.WebSocket {
    constructor(...args) {
      super(...args);
      this.addEventListener('open', () => capabilities && send());
    }
  };
})();
