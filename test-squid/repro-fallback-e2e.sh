#!/usr/bin/env bash
# W12: fallback 运行时 hash / 消费者 oracle（手动，需注入 squid 的 runner；不修改集群）。
# FAIL: hash 不一致 / #sha256 丢失 / 未知外链 host；SKIP(2): 非 fallback 集群；WARN: 网络/工具缺失。
RESULTS_DIR="$RESULTS_DIR"
[ -n "$RESULTS_DIR" ] || RESULTS_DIR=/tmp/test-squid-results
OUT="$RESULTS_DIR/fallback-e2e"
mkdir -p "$OUT"
python3 - "$OUT" <<'PY'
import hashlib, os, re, subprocess, sys, time
from urllib.parse import urlsplit

out = sys.argv[1]
probes = open(os.path.join(out, "probes.tsv"), "w", encoding="utf-8")
fails = warns = passes = 0
stamp = str(int(time.time()))
allowed = {"download.pytorch.org", "mirror.sjtu.edu.cn", "mirrors.huaweicloud.com"}
external = {"files.pythonhosted.org"}

def log(status, msg, detail):
    probes.write(f"{status}\t{msg}\t{detail}\n"); probes.flush()

def ok(msg, detail=""):
    global passes
    passes += 1; print(f"✅ {msg}"); log("PASS", msg, detail)

def warn(msg, detail=""):
    global warns
    warns += 1; print(f"⚠️ {msg}"); log("WARN", msg, detail)

def bad(msg, detail=""):
    global fails
    fails += 1; print(f"✗ {msg}"); log("FAIL", msg, detail)

def curl(url, name, timeout=120, maxsize=None, follow=False, direct=False, cache_no=False, extra=None):
    hdr = os.path.join(out, name + ".hdr")
    body = os.path.join(out, name + ".body")
    args = ["curl", "-sS", "--max-time", str(timeout), "-D", hdr, "-o", body, "-w", "%{http_code}"]
    if maxsize: args += ["--max-filesize", str(maxsize)]
    if follow: args += ["-L"]
    if direct: args += ["--noproxy", "*"]
    if cache_no: args += ["-H", "Cache-Control: no-cache"]
    if extra: args += extra
    args.append(url)
    proc = subprocess.run(args, capture_output=True, text=True)
    code = (proc.stdout or "000").strip() or "000"
    return code, hdr, body

def finish(rc):
    print(f"RESULT: pass={passes} fail={fails} warn={warns}")
    status = "SKIP" if rc == 2 else ("PASS" if rc == 0 and fails == 0 else "FAIL")
    with open(os.path.join(out, "timings.tsv"), "w", encoding="utf-8") as fh:
        fh.write("stage\tstatus\tseconds\nfallback-e2e\t" + status + "\t0\n")
    sys.exit(rc if rc == 2 else (1 if fails else 0))

# 1) policy probe
code, hdr, _ = curl("https://download.pytorch.org/whl/cpu/?w12_probe=" + stamp, "policy", timeout=60, cache_no=True)
if code == "000" or "x-fallback-proxy" not in open(hdr, encoding="utf-8", errors="ignore").read().lower():
    print(f"⏭️ 当前集群不是 fallback 策略（probe GET={code}）；W12 SKIP")
    log("SKIP", "policy probe; not fallback", "GET=" + code)
    finish(2)

# 2) index + link closure + #sha256
idx_url = "https://download.pytorch.org/whl/cpu/filelock/?w12_index=" + stamp
code, hdr, body = curl(idx_url, "index", timeout=90, cache_no=True)
if code != "200":
    warn(f"PyTorch filelock index GET={code}（网络/上游不可达）", idx_url)
    finish(0)
html = open(body, encoding="utf-8", errors="ignore").read()
links = []
for m in re.finditer(r"<a\b([^>]*)>", html, re.I):
    attrs = m.group(1)
    hm = re.search(r'href="([^"]+)"', attrs)
    if not hm:
        continue
    mm = re.search(r'data-(?:dist-info|core)-metadata="sha256=([0-9a-f]{64})"', attrs)
    links.append((hm.group(1), mm.group(1) if mm else ""))
unknown, ext_hosts, hashes = set(), set(), 0
for href, _ in links:
    if "#sha256=" in href:
        hashes += 1
    if href.startswith("/"):
        host = "download.pytorch.org"
    elif href.startswith("http://") or href.startswith("https://"):
        host = urlsplit(href).hostname or ""
    else:
        continue
    if host in allowed:
        pass
    elif host in external:
        ext_hosts.add(host)
    else:
        unknown.add(host)
if unknown:
    bad("index 出现未知外链 host: " + ",".join(sorted(unknown)), idx_url)
elif ext_hosts:
    warn("index 含 files.pythonhosted 外链（已知 residual）", idx_url)
if hashes == 0:
    bad("index 无 #sha256 链接（hash 声明丢失）", idx_url)
else:
    ok(f"index #sha256 链接存在（total={len(links)}）", idx_url)

# 3) pick one small object and verify hash via squid
cands = []
for href, mh in links:
    if "#sha256=" not in href:
        continue
    if not (href.endswith((".whl", ".zip")) or ".whl#" in href or ".zip#" in href or ".tar.gz#" in href):
        continue
    frag = href.split("#sha256=", 1)[1]
    if len(frag) < 16:
        continue
    cands.append((href, frag[:64], mh))
cands.sort(key=lambda x: (0 if "filelock-4.2.9" in x[0] else 1, 0 if "/pypi-packages/" in x[0] else 1, len(x[0])))
if not cands:
    bad("index 中无可抽样小对象（#sha256 wheel/zip）", idx_url)
    finish(0)
href, frag, mhash = cands[0]
nofrag = href.split("#", 1)[0]
if nofrag.startswith("/"):
    obj_url = "https://download.pytorch.org" + nofrag
elif nofrag.startswith(("http://", "https://")):
    obj_url = nofrag
else:
    obj_url = ""
if not obj_url:
    warn("抽样链接形态无法解析: " + href)
    finish(0)
code, _, obj = curl(obj_url, "obj", timeout=180, maxsize=20000000)
if code not in ("200", "206"):
    warn(f"抽样对象 GET={code}（网络/体积/上游），无法校验 hash", obj_url)
else:
    got = hashlib.sha256(open(obj, "rb").read()).hexdigest()
    if got == frag:
        ok("对象 sha256 == 页面 #sha256", obj_url)
    else:
        bad(f"对象 sha256 != 页面 #sha256（期望={frag} 实际={got}）", obj_url)

# 4) PEP658 metadata hash + non-HTML bytes
meta_url = ""
if mhash:
    meta_url = obj_url + ".metadata"
else:
    for h, mh in links:
        if mh and "filelock" in h:
            base = h.split("#", 1)[0]
            meta_url = ("https://download.pytorch.org" + base if base.startswith("/") else base) + ".metadata"
            mhash = mh
            break
if meta_url:
    code, mhdr, mbody = curl(meta_url, "meta", timeout=90, maxsize=5000000)
    if code != "200":
        warn(f"PEP658 metadata GET={code}（无法校验）", meta_url)
    elif "text/html" in open(mhdr, encoding="utf-8", errors="ignore").read().lower():
        bad("PEP658 metadata 被返回 HTML（可能被 sub_filter/错误页改写）", meta_url)
    else:
        got_m = hashlib.sha256(open(mbody, "rb").read()).hexdigest()
        if mhash and got_m != mhash:
            bad(f"PEP658 metadata sha256 != 页面声明（期望={mhash} 实际={got_m}）", meta_url)
        else:
            ok("PEP658 metadata 非 HTML 且 hash 一致/无声明", meta_url)
else:
    warn("页面未发现 PEP658 metadata 抽样链接；跳过 metadata 校验")

# 5) cross-tier direct hash sampling (known path mapping)
if obj_url.startswith("https://download.pytorch.org/pypi-packages/"):
    path = obj_url[len("https://download.pytorch.org"):]
    for tier in ("https://mirror.sjtu.edu.cn" + path, "https://ftp.sjtu.edu.cn" + path):
        code, _, tb = curl(tier, "tier", timeout=180, maxsize=20000000, follow=True, direct=True)
        if code not in ("200", "206"):
            warn(f"跨 tier 直连不可达: {tier} (GET={code})")
            continue
        th = hashlib.sha256(open(tb, "rb").read()).hexdigest()
        if th == frag:
            ok("跨 tier 直连 hash 一致: " + tier, "hash=" + th)
        else:
            bad(f"跨 tier 直连 hash 不一致: {tier}（期望={frag} 实际={th}）")

# 6) real consumers (pip/uv optional; hash mismatch fails, network/tool issues WARN)
pip = "pip" if subprocess.run(["which", "pip"], capture_output=True).returncode == 0 else ("pip3" if subprocess.run(["which", "pip3"], capture_output=True).returncode == 0 else None)
if pip:
    pdir = os.path.join(out, "pip"); os.makedirs(pdir, exist_ok=True)
    proc = subprocess.run([pip, "download", "--no-deps", "--no-cache-dir", "--disable-pip-version-check",
                           "--timeout", "60", "--retries", "1", "--index-url", "https://download.pytorch.org/whl/cpu/",
                           "--dest", pdir, "filelock"], capture_output=True, text=True)
    open(os.path.join(out, "pip.log"), "w", encoding="utf-8").write(proc.stdout + proc.stderr)
    if proc.returncode == 0:
        ok("pip download filelock 经 fallback 成功")
    elif re.search(r"hash mismatch|expected .*got|sha256", proc.stdout + proc.stderr, re.I):
        bad("pip download hash 校验失败", "see pip.log")
    else:
        warn("pip download 未成功（网络/版本/工具原因，见 pip.log）")
else:
    warn("pip 不可用，跳过真实消费者抽样")
if subprocess.run(["which", "uv"], capture_output=True).returncode == 0:
    udir = os.path.join(out, "uv"); os.makedirs(udir, exist_ok=True)
    proc = subprocess.run(["uv", "pip", "install", "--target", udir, "--index-url", "https://download.pytorch.org/whl/cpu/", "filelock"],
                          capture_output=True, text=True)
    open(os.path.join(out, "uv.log"), "w", encoding="utf-8").write(proc.stdout + proc.stderr)
    if proc.returncode == 0:
        ok("uv install filelock 经 fallback 成功")
    elif re.search(r"hash|checksum|sha256", proc.stdout + proc.stderr, re.I):
        bad("uv install hash 校验失败", "see uv.log")
    else:
        warn("uv install 未成功（网络/版本/工具原因，见 uv.log）")
else:
    warn("uv 不可用，跳过 uv 抽样")
finish(0)
PY
