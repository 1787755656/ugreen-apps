#!/usr/bin/env python3
"""生成商店目录 apps.json。

数据来源（全部以仓库现状为事实）：
  - scripts/apps/<slug>/meta.env        APP_ID / RELEASE_TITLE / HOMEPAGE_URL / SUPPORTED_ARCH / CATALOG_CATEGORY(可选)
  - apps/<slug>/<appid>/project.yaml    tag_types（分类缺省映射）、icon(rootfs_common/icon.png)
  - GitHub Releases（tag 形如 <slug>/vX.Y.Z[-rN]） 资产文件名给出真实的 upk_version（x.y.z.000N）
  - scripts/catalog/extra-apps.json     独立打包应用的静态条目；同名时给生成条目补展示信息

下载计数：CI 的 release 清理只保留每应用最近 2 个上游版本（reusable-build-app
的 MAX_VERSIONS），旧 release 连同资产的 download_count 一起消失，纯靠 GitHub
数不出真实总量。因此计数持久化在 scripts/catalog/download-counts.json：
按 appid 记 baseline（已被清理资产的计数总和，只增不减）+ assets（现存资产
最近一次见到的计数）。每次刷新把消失资产的计数折进 baseline，总数 =
baseline + 现存资产计数和，发新版 / 清理旧版都只会累加不会清零。

输出：仓库根 apps.json，字段契约见 ../（ugos-store 仓库）catalog/apps.json 与其 README。
usage:  GITHUB_TOKEN=... python3 scripts/ci/generate-catalog.py   （token 可选，匿名有速率限制）
"""
import json
import os
import re
import sys
import time
import urllib.request
from pathlib import Path

REPO = os.environ.get("GITHUB_REPOSITORY", "1787755656/ugreen-apps")
RAW_BASE = f"https://raw.githubusercontent.com/{REPO}/main"
ASSET_RE = re.compile(r"^(amd64|arm64)_(?:nasync_)?(?P<appid>.+)_(?P<ver>\d+\.\d+\.\d+\.\d{4})\.upk$")

# ugos-store 前端的分类枚举（App.tsx CATEGORIES）；meta.env 可用 CATALOG_CATEGORY 覆盖
TAG_TYPE_MAP = {
    "utility": "system", "system": "system", "devtool": "system",
    "driver": "system", "backup": "system", "security": "system",
    "media": "media", "download": "download",
}

# extra-apps.json 里允许覆盖「release 自动生成条目」的展示字段白名单。
# 故意不含 version / upk_version / release_tag / download_urls / updated_at /
# download_count / platforms / service_port：这些必须跟着真实 release 走。
CURATED_FIELDS = (
    "display_name", "description", "homepage_url", "icon_url",
    "category", "app_type", "install_params", "post_install_note",
    # 用户视角的当前版本更新说明：人工从 Release 精简/翻译而来，
    # 不放进 Release 自动字段，避免发版刷新冲掉策展内容。
    "release_notes",
)


def read_meta(path: Path) -> dict:
    meta = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        v = v.strip().strip('"').strip("'")
        if k in ("APP_ID", "FILE_PREFIX", "RELEASE_TITLE", "HOMEPAGE_URL", "SUPPORTED_ARCH", "CATALOG_CATEGORY"):
            meta[k] = v
    return meta


def read_project(py: Path) -> dict:
    """从 project.yaml 取 tag_types / port / app_type；PyYAML 缺席时优雅降级。"""
    out = {"tag_types": [], "port": None, "app_type": "native"}
    try:
        import yaml  # GitHub Actions 的 ubuntu runner 自带
        doc = yaml.safe_load(py.read_text(encoding="utf-8"))
        out["tag_types"] = doc.get("tag_types") or []
        out["port"] = doc.get("port")
        # app_type 优先级：project.yaml 显式 app_type > is_docker_app 推导 > native
        if doc.get("app_type"):
            out["app_type"] = doc["app_type"]
        elif doc.get("is_docker_app"):
            out["app_type"] = "docker"
        i18n = (doc.get("i18n") or {}).get("zh-CN") or {}
        out["name"] = i18n.get("name")
        out["description"] = (i18n.get("description") or "").strip()
        # path 型参数原样保留（生成 install_params 用）
        out["parameters"] = doc.get("parameters") or []
    except Exception as e:  # noqa: BLE001 —— 描述缺失不阻塞目录生成
        print(f"warn: parse {py}: {e}", file=sys.stderr)
    return out


def fetch_json(url: str, token: str, tries: int = 3) -> list:
    """抓 GitHub JSON，带重试。

    单次 100 条 release 的响应体接近 1MB，弱网/代理抖动时 urllib 会抛
    IncompleteRead（读到一半连接断了）。以前一次失败就让整个目录生成中断，
    现在退避重试；三次都失败才抛出。"""
    last = None
    for i in range(tries):
        req = urllib.request.Request(url)
        if token:
            req.add_header("Authorization", f"Bearer {token}")
        req.add_header("Accept", "application/vnd.github+json")
        req.add_header("User-Agent", "ugreen-apps-catalog")
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                raw = resp.read()
            return json.loads(raw)
        except Exception as e:  # noqa: BLE001 —— 网络/解析都可能抖，重试一次
            last = e
            if i + 1 < tries:
                print(f"warn: 抓取失败（{i + 1}/{tries}），重试: {e}", file=sys.stderr)
                time.sleep(1.5 * (i + 1))
    raise last


def fetch_releases() -> list:
    # 每页 30 条：响应体小（弱网/代理下 1MB 级的响应容易半途断开），
    # 页数多一点但每页都能重试，整体更稳。
    per_page = 30
    url = f"https://api.github.com/repos/{REPO}/releases?per_page={per_page}&page=1"
    releases, page = [], 1
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    while url:
        batch = fetch_json(url, token)
        releases.extend(batch)
        page += 1
        url = (f"https://api.github.com/repos/{REPO}/releases?per_page={per_page}&page={page}"
               if len(batch) == per_page else None)
    return [r for r in releases if not r.get("draft")]


def main() -> None:
    root = Path(__file__).resolve().parents[2]
    releases = fetch_releases()
    if not releases:
        # 空响应（限流/故障）时宁可失败：生成了空目录不说，还会把状态文件里
        # 的存活资产全部当成"被清理"折进 baseline，下次数回来就重复计数。
        print("error: releases API 返回空列表，跳过目录生成", file=sys.stderr)
        sys.exit(1)
    by_slug: dict[str, list[dict]] = {}
    for r in sorted(releases, key=lambda x: x.get("published_at") or "", reverse=True):
        slug = r["tag_name"].split("/", 1)[0]
        by_slug.setdefault(slug, []).append(r)  # API 已按时间倒序，第一个即最新

    # 下载计数持久化（机制见文件头注释）。
    state_path = root / "scripts/catalog" / "download-counts.json"
    try:
        state: dict[str, dict] = (
            json.loads(state_path.read_text(encoding="utf-8")) if state_path.exists() else {}
        )
    except Exception as e:  # noqa: BLE001 —— 状态损坏按空状态重建，计数从现存资产重攒
        print(f"warn: 读取 {state_path.name} 失败，按空状态重建: {e}", file=sys.stderr)
        state = {}

    current: dict[str, dict[str, int]] = {}
    for r in releases:
        for a in r.get("assets", []):
            m = ASSET_RE.match(a["name"])
            if m:
                current.setdefault(m.group("appid"), {})[a["name"]] = a.get("download_count", 0)

    for appid, cur in current.items():
        st = state.setdefault(appid, {"baseline": 0, "assets": {}})
        for name in list(st["assets"]):
            if name not in cur:  # 资产随旧 release 被清理，临走计数折进 baseline
                st["baseline"] += st["assets"].pop(name)
        for name, cnt in cur.items():
            # GitHub 的 download_count 异步聚合，偶发读到偏小的旧值；
            # 取历史最大值让展示计数单调不减，缓存追上来后自然对齐。
            st["assets"][name] = max(st["assets"].get(name, 0), cnt)

    downloads_by_appid = {
        appid: st["baseline"] + sum(st["assets"].values()) for appid, st in state.items()
    }

    new_state = json.dumps(state, ensure_ascii=False, sort_keys=True, indent=2) + "\n"
    if not state_path.exists() or state_path.read_text(encoding="utf-8") != new_state:
        state_path.write_text(new_state, encoding="utf-8")

    # 隐藏应用清单：列在 hidden-apps.json 里的 app_id 不产出目录条目（源内下架）。
    # 打包配置、release 与下载计数都保留，把条目从清单删掉即可恢复上架。
    hidden_path = root / "scripts/catalog" / "hidden-apps.json"
    try:
        hidden_apps = set(json.loads(hidden_path.read_text(encoding="utf-8")).get("apps", []))
    except FileNotFoundError:
        hidden_apps = set()
    except Exception as e:  # noqa: BLE001 —— 清单坏了不阻塞目录生成
        print(f"warn: 读取 {hidden_path.name} 失败，忽略隐藏清单: {e}", file=sys.stderr)
        hidden_apps = set()

    entries, missing = [], []
    # assets_by_app 只进 store.json（新版商店）；apps.json 维持旧形态不变。
    assets_by_app: dict[str, list] = {}
    for slug_dir in sorted((root / "apps").iterdir()):
        if not slug_dir.is_dir():
            continue  # 跳过 .DS_Store 之类混进来的文件
        slug = slug_dir.name
        rels = by_slug.get(slug)
        if not rels:
            missing.append(slug)
            continue
        rel = rels[0]
        meta_path = root / "scripts/apps" / slug / "meta.env"
        if not meta_path.exists():
            # 本地缺 meta.env 的半成品目录（正在接的新应用）不该拖垮整次生成：
            # 跳过并明确提示，CI 上正常仓库不会走到这里。
            print(f"warn: {slug} 缺 scripts/apps/{slug}/meta.env，跳过", file=sys.stderr)
            continue
        meta = read_meta(meta_path)
        app_id = meta.get("APP_ID", "")
        if not app_id:
            print(f"warn: {slug} meta.env 缺 APP_ID，跳过", file=sys.stderr)
            continue
        if app_id in hidden_apps:
            continue
        proj = read_project(slug_dir / app_id / "project.yaml")

        urls, upk_version, platforms = {}, "", []
        # assets[] 是新的资产清单：除了地址，还固化大小与 SHA-256。
        # 摘要取 GitHub Release 资产自带的 digest（上传时由 GitHub 计算），
        # 不依赖我们额外跑一遍 hash —— 它就是这次上传的字节摘要，改包必变。
        # 服务端/客户端据此做"字节有没有被改"的基准（非 GitHub 源或 API
        # 不可达时兜底；可控来源仍由客户端独立校验）。
        assets = []
        for a in rel.get("assets", []):
            m = ASSET_RE.match(a["name"])
            if not m or m.group("appid") != app_id:
                continue
            plat = m.group(1)
            urls[plat] = a["browser_download_url"]
            platforms.append(plat)
            upk_version = m.group("ver")
            digest = (a.get("digest") or "").strip().lower()
            sha = digest.split(":", 1)[1] if digest.startswith("sha256:") else ""
            asset = {
                "kind": "upk",
                "platform": plat,
                "url": a["browser_download_url"],
                "file_name": a["name"],
            }
            if a.get("size"):
                asset["size"] = int(a["size"])
            if sha:
                asset["sha256"] = sha
            assets.append(asset)
        downloads = downloads_by_appid.get(app_id, 0)
        if not urls:
            print(f"warn: {slug} 最新 release 无匹配 {app_id} 的 upk 资产，跳过", file=sys.stderr)
            continue

        icon = slug_dir / app_id / "rootfs_common" / "icon.png"
        tag_types = proj.get("tag_types") or []
        category = meta.get("CATALOG_CATEGORY") or TAG_TYPE_MAP.get(
            tag_types[0] if tag_types else "", "system")

        assets_by_app[app_id] = assets
        entries.append({
            "appname": app_id,
            "display_name": meta.get("RELEASE_TITLE") or proj.get("name") or slug,
            "description": proj.get("description", ""),
            "homepage_url": meta.get("HOMEPAGE_URL", ""),
            "updated_at": (rel.get("published_at") or "")[:10],
            "version": re.sub(r"\.\d{4}$", "", upk_version),
            "upk_version": upk_version,
            "release_tag": rel["tag_name"],
            "download_urls": urls,
            "service_port": proj.get("port") or 0,
            "icon_url": f"{RAW_BASE}/apps/{slug}/{app_id}/rootfs_common/icon.png" if icon.exists() else "",
            "download_count": downloads,
            "app_type": proj.get("app_type") or "native",
            "category": category,
            # 来源标记：ci = 本仓 apps/<slug>/ 源码经 CI 自动构建出包；
            # extra-apps.json 的静态条目会在下面标成 manual（各应用自有仓库
            # 手工打包上传）。商店前端据此显示「自动构建」标签。
            "build_source": "ci",
            "platforms": sorted(set(platforms)),
            # path 型参数提取：需要用户安装时填写的参数（如模型目录），
            # 商店前端据此在安装对话框收集路径后带参提交安装。
            "install_params": [
                {
                    "key": pp.get("key", ""),
                    "name": (pp.get("i18n") or {}).get("zh-CN", {}).get("name", pp.get("key", "")),
                    "description": (pp.get("i18n") or {}).get("zh-CN", {}).get("description", ""),
                }
                for pp in (proj.get("parameters") or [])
                if pp.get("type") == "path"
            ] or None,
        })

    # 额外应用清单有两类用途：
    #   1) 静态条目：不在 apps/ 下、由各应用自有仓库独立打包的应用（如商店本体
    #      com.personal.ugstore）。不参与 build-apps 构建，也不被目录刷新覆盖，
    #      从而实现商店自身的自更新。
    #   2) 展示信息覆盖：apps/ 下由 release 自动生成的条目，同名时把本清单里
    #      人工维护的展示字段（描述 / 图标 / 分类 / 安装参数 / 安装后提示等）
    #      合进去。版本、资产地址、更新时间、下载量仍以 GitHub Release 为准 ——
    #      发新版只传资产即可，应用信息不会被刷新冲掉。只写 appname + 展示字段
    #      的「纯覆盖条目」不会新增应用，只用于改分类等人工标注。
    extra_path = root / "scripts/catalog" / "extra-apps.json"
    if extra_path.exists():
        try:
            extra_apps = json.loads(extra_path.read_text(encoding="utf-8")).get("apps", [])
            by_name = {e.get("appname"): e for e in entries}
            for e in extra_apps:
                name = e.get("appname")
                if not name:
                    continue
                if name in by_name:
                    for key in CURATED_FIELDS:
                        if key in e:
                            by_name[name][key] = e[key]
                    continue
                # 纯覆盖条目：只声明 appname + CURATED_FIELDS 里的展示字段
                # （典型是用它改 category，如 apps/ 下自动生成的应用）。本次
                # 没有对应生成条目（暂无可用 release）时直接跳过，绝不当成
                # 静态条目塞进目录 —— 否则前端会拿到一条没有下载地址的残缺条目。
                if not e.get("download_urls") and not e.get("download_url"):
                    print(f"warn: 覆盖条目 {name} 本次无生成条目，跳过", file=sys.stderr)
                    continue
                e = dict(e)
                # 静态条目 = 各应用自有仓库手工打包上传（不在本仓 apps/ 下，
                # 不参与 build-apps）。标记出来，商店前端据此显示「自动构建」
                # 与否——忘了标记会让手工包被误当成自动构建。
                e["build_source"] = "manual"
                # 计数同样从本仓 release 资产累加；仓库里没有该 appid 的
                # 资产（release 托管在别处）时保留条目手填的值。
                total = downloads_by_appid.get(name, 0)
                if total:
                    e["download_count"] = total
                entries.append(e)
                by_name[name] = e
        except Exception as e:  # noqa: BLE001
            print(f"warn: 读取 extra-apps.json 失败: {e}", file=sys.stderr)

    # apps.json：旧版商店的契约，字段与历史逐字一致（绝不加 assets）。
    old_out = json.dumps({"apps": entries}, ensure_ascii=False, indent=2) + "\n"
    (root / "apps.json").write_text(old_out, encoding="utf-8")

    # store.json：新版商店（ugstore-admin 0.1.0.0070+ / 服务端 0.1.0.0070+）。
    # 在旧条目上补 assets[]（含 size / sha256），其余字段保持一致，
    # 这样新商店能拿到摘要基准，旧商店继续读 apps.json 完全不受影响。
    new_entries = []
    for e in entries:
        n = dict(e)
        # 静态条目自己声明了 assets 就尊重它，不覆盖。
        if "assets" not in n:
            a = assets_by_app.get(n.get("appname"))
            if a:
                n["assets"] = a
        new_entries.append(n)
    new_out = json.dumps({"schema": 2, "apps": new_entries}, ensure_ascii=False, indent=2) + "\n"
    (root / "store.json").write_text(new_out, encoding="utf-8")

    print(f"apps.json: {len(entries)} 个应用（旧版契约）" + (f"；无 release: {missing}" if missing else ""))
    print(f"store.json: {len(new_entries)} 个应用，{sum(1 for e in new_entries if e.get('assets'))} 个带 assets")


if __name__ == "__main__":
    main()
