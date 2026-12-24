import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  cpSync,
} from "node:fs";
import { fileURLToPath } from "node:url";
import path from "node:path";
if (process.platform !== "darwin")
  throw new Error("HiGhostty only supports macOS");
const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const cache =
  process.env.HIGHOSTTY_BUILD_CACHE || "/private/tmp/highostty-native-build";
const vendor = path.join(repo, "src-tauri/vendor");
mkdirSync(cache, { recursive: true });
mkdirSync(vendor, { recursive: true });
function run(cmd, args, cwd = cache) {
  const r = spawnSync(cmd, args, { cwd, stdio: "inherit" });
  if (r.status !== 0) throw new Error(`${cmd} failed (${r.status})`);
}
function download(url, dest, hash) {
  if (!existsSync(dest))
    run("curl", ["-fLsS", "--retry", "3", url, "-o", dest]);
  if (
    hash &&
    createHash("sha256").update(readFileSync(dest)).digest("hex") !== hash
  )
    throw new Error(`Checksum mismatch: ${dest}`);
}
const archive = path.join(cache, "ghostty-1.4.0.tar.gz");
download(
  "https://codeload.github.com/ghostty-org/ghostty/tar.gz/refs/tags/v1.4.0",
  archive,
  "2e2a2516f9bea89a4991ad7c9401b77682eed366387a5b1d7c629472b5d11a43",
);
const source = path.join(cache, "ghostty-1.4.0");
if (!existsSync(source)) run("tar", ["-xzf", archive]);
let zig = process.env.HIGHOSTTY_ZIG;
if (!zig) {
  let arch =
    process.env.HIGHOSTTY_ZIG_HOST_ARCH ||
    (process.arch === "arm64" ? "aarch64" : "x86_64");
  const sdk = spawnSync("xcrun", ["--show-sdk-path"], {
    encoding: "utf8",
  }).stdout.trim();
  if (
    arch === "aarch64" &&
    !/\barm64-macos\b/.test(
      // 只看最上層的 targets 行；re-export 區段的 arm64-macos 不代表 libSystem 本身有 arm64 stub
      readFileSync(path.join(sdk, "usr/lib/libSystem.tbd"), "utf8").match(
        /^targets:.*$/m,
      )?.[0] ?? "",
    )
  ) {
    arch = "x86_64";
    console.log(
      "SDK arm64e stubs: using Rosetta-hosted Zig to build the universal library.",
    );
  }
  const zigArchive = path.join(cache, `zig-${arch}-macos-0.17.0.tar.xz`);
  download(
    `https://ziglang.org/download/0.17.0/zig-${arch}-macos-0.17.0.tar.xz`,
    zigArchive,
    arch === "aarch64"
      ? "b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a"
      : "4f9a1c5269aa17ebda5e6d3c2b89d6cbf36f7d2b22a0306e9ab98f25f95529c6",
  );
  zig = path.join(cache, `zig-${arch}-macos-0.17.0/zig`);
  if (!existsSync(zig)) run("tar", ["-xJf", zigArchive]);
}
run("python3", [path.join(repo, "scripts/patch-ghostty.py"), source]);
// Zig 0.17 的 build 已移除 --global-cache-dir
process.env.ZIG_GLOBAL_CACHE_DIR = path.join(cache, "zig-cache");
run(
  zig,
  [
    "build",
    "-Doptimize=ReleaseFast",
    "-Dapp-runtime=none",
    "-Demit-exe=false",
    "-Demit-xcframework=false",
    "-Demit-macos-app=false",
    "-Dsentry=false",
    "-Di18n=false",
    "-Dversion-string=1.4.0",
  ],
  source,
);
cpSync(
  path.join(source, "zig-out/lib/libghostty.a"),
  path.join(vendor, "libghostty.a"),
);
cpSync(path.join(source, "zig-out/share"), path.join(vendor, "share"), {
  recursive: true,
});
console.log("Ghostty 1.4.0 universal library and resources ready.");
