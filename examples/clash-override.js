/**
 * Mihomo / Clash Verge Rev / Clash Party Fail-Closed Override Script
 *
 * Purpose:
 *   Hard-locks your Claude proxy group to an explicit allowlist of residential
 *   proxy nodes. If a subscription update accidentally injects datacenter nodes
 *   or DIRECT, they are stripped; if all residential nodes disappear, the group
 *   fails closed to ["REJECT"] instead of falling back to DIRECT or a VPS IP.
 *
 * Usage:
 *   1. Edit CLAUDE_GROUP and RESIDENTIAL_NODES below to match your profile.
 *   2. Add this file as a Global / Profile Merge Script in Clash Verge Rev or
 *      Clash Party (Mihomo).
 */

const CLAUDE_GROUP = "Claude";
const RESIDENTIAL_NODES = [
  "us-residential-anytls",
  "us-residential-vless",
];

function main(config) {
  if (!config || typeof config !== "object") {
    return config;
  }

  // Ensure UDP is enabled on every proxy node so QUIC & DNS do not fall back off-TUN.
  if (Array.isArray(config.proxies)) {
    for (const proxy of config.proxies) {
      if (proxy && typeof proxy === "object" && proxy.udp === undefined) {
        proxy.udp = true;
      }
    }
  }

  // Fail-closed allowlist filter for the Claude selector group.
  if (Array.isArray(config["proxy-groups"])) {
    const existingProxies = new Set(
      (config.proxies || []).map((p) => p && p.name).filter(Boolean)
    );
    const allowed = RESIDENTIAL_NODES.filter((name) => existingProxies.has(name));

    for (const group of config["proxy-groups"]) {
      if (group && group.name === CLAUDE_GROUP) {
        group.proxies = allowed.length > 0 ? allowed : ["REJECT"];
      }
    }
  }

  return config;
}
