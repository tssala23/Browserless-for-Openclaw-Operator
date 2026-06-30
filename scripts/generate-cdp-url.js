#!/usr/bin/env node

const namespace = process.env.NAMESPACE || "taj-claw";
const clawName = process.env.CLAW_NAME || "instance";
const browserName = process.env.BROWSER_NAME || "openclaw-browser";

const launch = {
  args: [
    "--no-sandbox",
    "--disable-setuid-sandbox",
    "--disable-dev-shm-usage",
    `--proxy-server=http://${clawName}-proxy.${namespace}.svc:8080`,
  ],
};

const encodedLaunch = encodeURIComponent(JSON.stringify(launch));

console.log(`ws://${browserName}.${namespace}.svc:3000?launch=${encodedLaunch}`);
