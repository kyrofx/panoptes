// Reference viewer for Panoptes temporary links. See docs/API.md ("Temporary links").
// The link is https://<host>/s/<CODE>#k=<base64url key>. The fragment never leaves the browser.
// Serve with: Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self';
//             connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'
"use strict";

(() => {
  const status = document.getElementById("status");
  const fail = (message) => { status.textContent = message; };

  const code = location.pathname.split("/").filter(Boolean).pop() || "";
  const keyText = new URLSearchParams(location.hash.slice(1)).get("k");
  if (!/^[A-Za-z0-9]+$/.test(code) || !keyText) {
    fail("This link is incomplete. Ask for a new one.");
    return;
  }

  const fromBase64 = (text) => {
    const normal = text.replace(/-/g, "+").replace(/_/g, "/");
    const padded = normal + "=".repeat((4 - (normal.length % 4)) % 4);
    return Uint8Array.from(atob(padded), (c) => c.charCodeAt(0));
  };

  const aad = new TextEncoder().encode("panoptes.v1.share" + code);
  let keyPromise;
  try {
    const raw = fromBase64(keyText);
    if (raw.length !== 32) throw new Error("bad key length");
    keyPromise = crypto.subtle.importKey("raw", raw, { name: "AES-GCM" }, false, ["decrypt"]);
  } catch {
    fail("This link is damaged. Ask for a new one.");
    return;
  }

  const render = (value) => {
    document.getElementById("name").textContent = String(value.name || "Shared location");
    const lat = Number(value.latitude), lon = Number(value.longitude);
    document.getElementById("coords").textContent = `${lat.toFixed(5)}, ${lon.toFixed(5)}`;
    const accuracy = Number(value.horizontalAccuracy);
    document.getElementById("accuracy").textContent = accuracy >= 0 ? `±${Math.round(accuracy)} m` : "Unknown";
    const updated = new Date(value.timestamp);
    document.getElementById("updated").textContent = isNaN(updated) ? "Unknown" : updated.toLocaleString();
    const maps = document.getElementById("maps");
    maps.href = `https://maps.apple.com/?ll=${lat},${lon}&q=${encodeURIComponent(value.name || "Shared location")}`;
    maps.hidden = false;
    document.getElementById("details").hidden = false;
    status.textContent = "";
  };

  const refresh = async () => {
    try {
      const response = await fetch(`/s/${encodeURIComponent(code)}/location`, {
        cache: "no-store", credentials: "omit", referrerPolicy: "no-referrer",
      });
      if (response.status === 404 || response.status === 410) {
        fail("This link has expired or was turned off.");
        return false;
      }
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const box = await response.json();
      const plaintext = await crypto.subtle.decrypt(
        { name: "AES-GCM", iv: fromBase64(box.nonce), additionalData: aad, tagLength: 128 },
        await keyPromise,
        fromBase64(box.ciphertext),
      );
      render(JSON.parse(new TextDecoder().decode(plaintext)));
      return true;
    } catch {
      fail("Couldn't decrypt this location. The link may be wrong or out of date.");
      return true;
    }
  };

  refresh().then((keepGoing) => {
    if (keepGoing) setInterval(refresh, 30000);
  });
})();
