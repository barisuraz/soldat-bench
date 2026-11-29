// Where the player finds the web game (Soldat Reloaded built for the browser: main.js,
// soldat-reloaded.wasm, reloaded-assets.zip, assets/): ?game=<url> on the player's address (a
// test), else the site's own copy, game/ beside player/. A path on this site: the game's assets.js
// encodes each part of the address it builds, so the game must be same-origin.
export function gameBase() {
  const q = new URLSearchParams(location.search).get('game');
  if (q) return new URL(q.endsWith('/') ? q : q + '/', location.href).pathname;
  return new URL('../game/', import.meta.url).pathname;
}
