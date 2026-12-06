// 拾光便签 — UGOS Pro 原生应用启动引导
//
// 由 project.yaml 的 start_cmd 通过 `bin/node -e "import(.../bootstrap.mjs)"` 载入。
// 职责：把 UGOS 沙箱的 UGAPP_* 目录翻译成上游认的路径与环境变量，再加载编译后的服务端。
//
// 上游原生入口 fnos/native/main.mjs 不能直接用：它强制 FNOS_NATIVE=1（监听 unix socket、
// 走飞牛账号网关），UGOS 既没有那条 socket 也没有飞牛账号体系。这里改用上游的
// 「普通 Web 模式」：TCP 端口 + 应用自建账号（SUPERADMIN / SUPERADMINPASSWORD）。
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { randomBytes } from "node:crypto";
import path from "node:path";
import { pathToFileURL } from "node:url";

// 与 project.yaml 的 port 一致
const DEFAULT_PORT = 25176;
const DEFAULT_ADMIN_USER = "admin";
const DEFAULT_ADMIN_PASSWORD = "shiguang123";

const installDir = path.resolve(path.dirname(process.execPath), "..");
const dataDir = process.env.UGAPP_DATA_DIR || path.join(installDir, "data");
const logDir = process.env.UGAPP_LOG_DIR || path.join(installDir, "log");
const cacheDir = process.env.UGAPP_CACHE_DIR || path.join(installDir, "cache");
const appDir = path.join(installDir, "app");

// 沙箱里没有 /tmp：Node 的 os.tmpdir() 跟着 TMPDIR 走，必须换到可写目录
const tmpDir = path.join(cacheDir, "tmp");

for (const dir of [
  dataDir,
  logDir,
  cacheDir,
  tmpDir,
  path.join(dataDir, "data"),
  path.join(dataDir, "images"),
]) {
  await mkdir(dir, { recursive: true, mode: 0o700 });
}

process.env.TMPDIR = tmpDir;
process.env.TMP = tmpDir;
process.env.TEMP = tmpDir;
// 沙箱没有真实家目录，避免 libvips / node 往不存在的地方写
process.env.HOME = dataDir;

process.env.NODE_ENV = "production";
process.env.PORT = String(process.env.SHIGUANG_PORT || DEFAULT_PORT);
// inner 模式下页面由 UGOS 网关从 www/ 静态 serve，只有 /api/* 反代到本进程；
// 这里把 distDir 也指到 www，直连端口时同样能打开界面，不必在包里放两份前端。
process.env.FNOS_WEB_DIR = path.join(installDir, "www");
// 便签正文属于私有数据：强制登录，禁止匿名读写
process.env.REQUIRE_LOGIN = "true";

// 管理员账号：预设 admin / shiguang123，装在 data/admin-account.json 里可以覆盖
// （{"username":"...","password":"..."}，改完重启应用）。密码里不要有英文单引号。
const adminFile = path.join(dataDir, "admin-account.json");
let adminUser = DEFAULT_ADMIN_USER;
let adminPassword = DEFAULT_ADMIN_PASSWORD;
try {
  const saved = JSON.parse(await readFile(adminFile, "utf8"));
  if (typeof saved?.username === "string" && saved.username.trim()) {
    adminUser = saved.username.trim();
  }
  if (typeof saved?.password === "string" && saved.password.trim()) {
    adminPassword = saved.password.trim();
  }
} catch (error) {
  if (error.code !== "ENOENT") {
    console.error(`[shiguang] admin-account.json 解析失败，回退默认账号：${error.message}`);
  }
}
process.env.SUPERADMIN = (process.env.SHIGUANG_ADMIN_USER || "").trim() || adminUser;
process.env.SUPERADMINPASSWORD =
  (process.env.SHIGUANG_ADMIN_PASSWORD || "").trim() || adminPassword;
process.env.DATA_STORAGE_DIR = path.join(dataDir, "data");
process.env.IMAGE_STORAGE_DIR = path.join(dataDir, "images");
process.env.TZ = process.env.TZ || "Asia/Shanghai";

// 会话密钥必须跨重启稳定，否则每次重启所有人都被踢下线
const secretFile = path.join(dataDir, "session-secret");
try {
  const saved = (await readFile(secretFile, "utf8")).trim();
  if (saved) process.env.SESSION_SECRET = saved;
} catch {}
if (!process.env.SESSION_SECRET) {
  const secret = randomBytes(32).toString("base64url");
  await writeFile(secretFile, secret, { mode: 0o600 });
  process.env.SESSION_SECRET = secret;
}

// 工作目录切到数据目录：安装目录只读，任何相对写入都不该落在那儿
process.chdir(dataDir);

console.log(
  `[shiguang] install=${installDir} data=${dataDir} port=${process.env.PORT} admin=${process.env.SUPERADMIN}`,
);

await import(pathToFileURL(path.join(appDir, "dist-server", "server", "index.js")).href);
