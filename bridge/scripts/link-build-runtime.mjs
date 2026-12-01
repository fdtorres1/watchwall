import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const bridgeDir = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const localBridgeDir = path.resolve(bridgeDir, "../local/bridge");
const bridgeNodeModules = path.join(bridgeDir, "node_modules");

if (process.argv.includes("--clean-dist")) {
  fs.rmSync(path.join(localBridgeDir, "dist"), { recursive: true, force: true });
}
if (process.argv.includes("--clean-test")) {
  fs.rmSync(path.join(localBridgeDir, "test-out"), { recursive: true, force: true });
}

fs.mkdirSync(localBridgeDir, { recursive: true });

const pkgPath = path.join(localBridgeDir, "package.json");
const desiredPkg = '{"type":"module"}\n';
let currentPkg;
try {
  currentPkg = fs.readFileSync(pkgPath, "utf8");
} catch (error) {
  if (!(error && typeof error === "object" && "code" in error && error.code === "ENOENT")) {
    throw error;
  }
}
if (currentPkg !== desiredPkg) {
  const tmpPkg = path.join(localBridgeDir, `.package.json.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`);
  fs.writeFileSync(tmpPkg, desiredPkg, "utf8");
  fs.renameSync(tmpPkg, pkgPath);
}

if (fs.existsSync(bridgeNodeModules)) {
  const linkPath = path.join(localBridgeDir, "node_modules");
  let existingTarget;
  try {
    const stat = fs.lstatSync(linkPath);
    if (!stat.isSymbolicLink()) {
      throw new Error(`Refusing to overwrite non-symlink path: ${linkPath}`);
    }
    existingTarget = path.resolve(localBridgeDir, fs.readlinkSync(linkPath));
  } catch (error) {
    if (!(error && typeof error === "object" && "code" in error && error.code === "ENOENT")) {
      throw error;
    }
  }

  if (existingTarget !== bridgeNodeModules) {
    const tmpLink = path.join(localBridgeDir, `.node_modules.tmp.${process.pid}.${Math.random().toString(16).slice(2)}`);
    fs.symlinkSync(bridgeNodeModules, tmpLink, "dir");
    fs.renameSync(tmpLink, linkPath);
  }
}
