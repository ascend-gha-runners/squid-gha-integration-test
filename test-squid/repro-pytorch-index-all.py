#!/usr/bin/env python3
"""W7: PyTorch /whl/cpu 全量 113 包索引改写一致性（经 squid 代理）。

背景：pytorchIndex 把 download.pytorch.org/whl/*/ 改写到 SJTU 镜像
（mirror.sjtu.edu.cn/pytorch-wheels/）。2026-12-16 的 mirror monitor 报告显示
/whl/cpu/ 根索引 113 个包在 SJTU 侧一一对应（文件名 + sha256 0 差异），但链接
host 分三类：sjtu_pytorch / sjtu_pypi / nvidia_cn。本用例覆盖全部 113 个包，
验证改写对每一个包都成立，而不是只抽 torch/anyio 几个样本。

断言（逐包）：
  1. 经代理 GET https://download.pytorch.org/whl/cpu/<pkg>/ → 200，页面是镜像页
     （含 /pytorch-wheels/ 或 /pypi-packages/ 或 pypi.nvidia.cn 链接）；
  2. 该页文件条目（basename + sha256 声明）与官方直连页（--noproxy 等价）一致；
  3. 链接分类只允许三类：/pytorch-wheels/、/pypi-packages/（客户端拼回
     download.pytorch.org，由前缀规则接住）、https://pypi.nvidia.cn/（第三 host，
     不改写、原样放行）；出现其它形态判红；
  4. 每个包按"存在的路由类别"各抽 1 个文件经代理请求，返回 200/206（跟随 301）；
  5. 根索引包列表与官方直连一致，数量打印（当前 113）。

依赖：runner 已注入 squid（HTTP(S)_PROXY + CA，Python 用 SSL_CERT_FILE）。
直连官方页失败（无直连出口）时，该项记 WARN 并跳过官方对比，其余断言照跑。
"""
import os
import re
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

RESULT_DIR = os.environ.get("RESULT_DIR") or os.environ.get("RESULTS") or "/tmp/test-squid-results"
os.makedirs(RESULT_DIR, exist_ok=True)
PHASE = os.path.join(RESULT_DIR, "pytorch-index-all.phase.log")
TSV = os.path.join(RESULT_DIR, "pytorch-index-all.tsv")
INDEX = os.environ.get("PT_INDEX", "https://download.pytorch.org/whl/cpu/")
if not INDEX.endswith("/"):
    INDEX += "/"
TIMEOUT = int(os.environ.get("PT_TIMEOUT", "60"))

PASS = 0
FAIL = 0
WARN = 0
SKIP = 0
phase_lines = []
tsv_lines = []


def log(msg):
    print(msg, flush=True)
    phase_lines.append(msg)


def mark(name, status, msg):
    global PASS, FAIL, WARN, SKIP
    if status == "PASS":
        PASS += 1
    elif status == "FAIL":
        FAIL += 1
    elif status == "WARN":
        WARN += 1
    else:
        SKIP += 1
    log(f"### [{name}] {status} — {msg}")
    tsv_lines.append(f"{name}\t{status}\t{msg}")


def write_logs():
    with open(PHASE, "w", encoding="utf-8") as f:
        f.write("\n".join(phase_lines) + "\n")
    with open(TSV, "w", encoding="utf-8") as f:
        f.write("\n".join(tsv_lines) + "\n")


CTX = ssl.create_default_context()


def _opener(proxy):
    if proxy:
        return urllib.request.build_opener(urllib.request.HTTPSHandler(context=CTX))
    return urllib.request.build_opener(
        urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=CTX)
    )


def fetch(url, proxy=True, timeout=None, extra_headers=None, read_bytes=None):
    req = urllib.request.Request(
        url, headers={"User-Agent": "squid-w7/1.0", **(extra_headers or {})}
    )
    op = _opener(proxy)
    try:
        with op.open(req, timeout=timeout or TIMEOUT) as r:
            body = r.read() if read_bytes is None else r.read(read_bytes)
            return r.status, body
    except urllib.error.HTTPError as e:
        body = e.read() if read_bytes is None else e.read(read_bytes)
        return e.code, body


HREF_RE = re.compile(r'href="([^"]*)"')


def hrefs(html):
    return HREF_RE.findall(html)


def is_file_href(h):
    """镜像页里除目录（以 / 结尾）外的 href 都是文件对象：
    .whl / .tar.gz / .zip / .exe / .egg ... 全部计入（2026-12-16 实测 numpy/pillow 有
    .exe/.egg，若只认 .whl/.tar.gz/.zip 会漏掉约 980 个唯一文件）。
    但官方 nvidia-* 页面底部带 NVIDIA 页脚（developer.nvidia.com 的 contact/terms
    两个无扩展名外链），不能当文件条目——按 basename 有扩展名过滤（2026-12-21
    wlcb-001 实测 29 个 nvidia 包因此误报）。"""
    path = h.split("#", 1)[0]
    if not path or path.endswith("/"):
        return False
    base = urllib.parse.unquote(path.rsplit("/", 1)[-1])
    return bool(re.search(r"\.[A-Za-z0-9]{1,5}$", base))


def file_entries(html):
    """basename -> sha256 声明（无声明为空串）。"""
    out = {}
    for h in hrefs(html):
        if not is_file_href(h):
            continue
        u, _, frag = h.partition("#")
        base = urllib.parse.unquote(u.rsplit("/", 1)[-1])
        sha = ""
        if frag.startswith("sha256="):
            sha = frag.split("=", 1)[1]
        out[base] = sha
    return out


def classify(h):
    """镜像页链接分类 -> (kind, 客户端将会请求的 URL)。"""
    u = h.split("#", 1)[0]
    if u.startswith("/pytorch-wheels/"):
        return "sjtu_pytorch", "https://download.pytorch.org" + u
    if u.startswith("/pypi-packages/"):
        return "sjtu_pypi", "https://download.pytorch.org" + u
    if u.startswith("https://pypi.nvidia.cn/"):
        return "nvidia_cn", u
    if u.startswith("/"):
        return "other", u
    if u.startswith("https://"):
        return "other", u
    return "other", u


def range_check(url, proxy=True):
    """Range 0-1023，跟随重定向；返回最终状态码（读取前 2KB 即关闭）。"""
    try:
        st, _ = fetch(
            url,
            proxy=proxy,
            extra_headers={"Range": "bytes=0-1023"},
            read_bytes=2048,
            timeout=TIMEOUT,
        )
        return st
    except Exception as e:  # noqa: BLE001
        return f"ERR:{type(e).__name__}:{str(e)[:60]}"


def check_package(pkg):
    url = INDEX + pkg + "/"
    result = {"pkg": pkg, "bad": [], "warn": [], "classes": [], "files": 0, "links": 0}
    try:
        st, body = fetch(url, proxy=True)
    except Exception as e:  # noqa: BLE001
        result["bad"].append(f"代理取索引异常 {type(e).__name__}:{str(e)[:60]}")
        return result
    if st != 200:
        result["bad"].append(f"代理取索引 HTTP {st}")
        return result
    html_p = body.decode("utf-8", "replace")
    # 必须是镜像页：出现镜像路径或 nvidia_cn 链接
    if not (
        "/pytorch-wheels/" in html_p
        or "/pypi-packages/" in html_p
        or "pypi.nvidia.cn" in html_p
    ):
        result["bad"].append("索引页不含镜像特征（未落到 SJTU 镜像页）")
        return result
    f_p = file_entries(html_p)
    result["files"] = len(f_p)
    result["links"] = sum(1 for h in hrefs(html_p) if is_file_href(h))
    # 与官方直连页逐条比对
    try:
        st_o, body_o = fetch(url, proxy=False)
        if st_o != 200:
            result["warn"].append(f"官方直连 HTTP {st_o}")
        else:
            f_o = file_entries(body_o.decode("utf-8", "replace"))
            if f_o != f_p:
                only_o = sorted(set(f_o) - set(f_p))[:3]
                only_p = sorted(set(f_p) - set(f_o))[:3]
                sha_diff = [
                    n for n in set(f_o) & set(f_p) if f_o[n] and f_p[n] and f_o[n] != f_p[n]
                ][:3]
                result["bad"].append(
                    f"与官方不一致 only_official={only_o} only_sjtu={only_p} sha_diff={sha_diff}"
                )
    except Exception as e:  # noqa: BLE001
        result["warn"].append(f"官方直连不可用 {type(e).__name__}:{str(e)[:50]}")
    # 链接分类
    classes = {}
    others = []
    for h in hrefs(html_p):
        if not is_file_href(h):
            continue
        kind, u = classify(h)
        if kind == "other":
            others.append(h.split("#", 1)[0])
        else:
            classes.setdefault(kind, []).append(u)
    result["classes"] = sorted(classes)
    if others:
        result["bad"].append(f"未知链接形态 {others[:2]}")
    # 每类抽 1 个文件经代理请求
    for kind, urls in sorted(classes.items()):
        st = range_check(urls[0], proxy=True)
        if st not in (200, 206):
            result["bad"].append(f"{kind} 文件不可取（{urls[0][:100]} → {st}）")
    return result


def main():
    log(f"== W7 PyTorch 全量索引改写：index={INDEX} ==")
    if not (
        os.environ.get("HTTPS_PROXY")
        or os.environ.get("https_proxy")
        or os.environ.get("HTTP_PROXY")
        or os.environ.get("http_proxy")
    ):
        mark("w7", "SKIP", "无 HTTP(S)_PROXY（runner 未注入 squid）")
        write_logs()
        print(f"RESULT: pass={PASS} fail={FAIL} warn={WARN} skip={SKIP}")
        return 0
    # 1) 根索引：经代理 vs 官方直连
    try:
        st, body = fetch(INDEX, proxy=True)
    except Exception as e:  # noqa: BLE001
        mark("w7-root", "FAIL", f"经代理取根索引异常 {type(e).__name__}:{str(e)[:60]}")
        write_logs()
        print(f"RESULT: pass={PASS} fail={FAIL} warn={WARN} skip={SKIP}")
        return 1
    if st != 200:
        mark("w7-root", "FAIL", f"经代理取根索引 HTTP {st}")
        write_logs()
        print(f"RESULT: pass={PASS} fail={FAIL} warn={WARN} skip={SKIP}")
        return 1
    html_p = body.decode("utf-8", "replace")

    def pkgs_of(html):
        return sorted(
            {
                h.rstrip("/").rsplit("/", 1)[-1]
                for h in hrefs(html)
                if h.endswith("/") and not h.startswith("http")
            }
        )

    pkgs = pkgs_of(html_p)
    official_ok = False
    try:
        st_o, body_o = fetch(INDEX, proxy=False)
        if st_o == 200:
            official_ok = True
            pkgs_o = pkgs_of(body_o.decode("utf-8", "replace"))
            if pkgs_o == pkgs:
                mark("w7-root", "PASS", f"根索引包列表一致（{len(pkgs)} 个包）")
            else:
                only_o = sorted(set(pkgs_o) - set(pkgs))[:5]
                only_p = sorted(set(pkgs) - set(pkgs_o))[:5]
                mark(
                    "w7-root",
                    "FAIL",
                    f"根索引包列表不一致 only_official={only_o} only_sjtu={only_p}",
                )
        else:
            mark("w7-root", "WARN", f"官方直连根索引 HTTP {st_o}，跳过包列表对比")
    except Exception as e:  # noqa: BLE001
        mark("w7-root", "WARN", f"官方直连不可用 {type(e).__name__}:{str(e)[:50]}，跳过包列表对比")
    if not pkgs:
        mark("w7-root", "FAIL", "根索引未解析出任何包")
        write_logs()
        print(f"RESULT: pass={PASS} fail={FAIL} warn={WARN} skip={SKIP}")
        return 1
    if official_ok and len(pkgs) != 113:
        mark("w7-root", "WARN", f"包数为 {len(pkgs)}（预期 113，可能上游有变动，仅留档）")

    # 2) 全量逐包
    results = []
    with ThreadPoolExecutor(max_workers=8) as ex:
        for r in ex.map(check_package, pkgs):
            results.append(r)
    total_files = 0
    total_links = 0
    bad_pkgs = []
    warn_pkgs = []
    route_counts = {"sjtu_pytorch": 0, "sjtu_pypi": 0, "nvidia_cn": 0}
    for r in results:
        total_files += r["files"]
        total_links += r["links"]
        for c in r["classes"]:
            route_counts[c] = route_counts.get(c, 0) + 1
        tsv_lines.append(
            f"pkg:{r['pkg']}\t{'FAIL' if r['bad'] else 'PASS'}\t"
            f"files={r['files']} links={r['links']} routes={','.join(r['classes'])} "
            f"{'| '.join(r['bad'])} {'| '.join(r['warn'])}".strip()
        )
        if r["bad"]:
            bad_pkgs.append(r)
        elif r["warn"]:
            warn_pkgs.append(r)
    if bad_pkgs:
        for r in bad_pkgs[:10]:
            log(f"  FAIL {r['pkg']}: {'; '.join(r['bad'])[:300]}")
        mark("w7-all", "FAIL", f"{len(bad_pkgs)}/{len(pkgs)} 个包不一致/不可取")
    else:
        mark(
            "w7-all",
            "PASS",
            f"{len(pkgs)} 个包全部通过（{total_links} 条文件链接 / {total_files} 个唯一文件；路由包数 {route_counts}）",
        )
    if warn_pkgs:
        mark("w7-warn", "WARN", f"{len(warn_pkgs)} 个包有警告（例：{warn_pkgs[0]['pkg']}: {warn_pkgs[0]['warn'][0][:120]}）")

    log("")
    write_logs()
    print(f"RESULT: pass={PASS} fail={FAIL} warn={WARN} skip={SKIP}")
    return 1 if FAIL else 0


if __name__ == "__main__":
    sys.exit(main())
