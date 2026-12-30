"""Shared corpus and semantic constants for the fallback model (stdlib only)."""
from __future__ import annotations

# Public URL classes used by the model, extractor (helper decisions) and tests.
# kind: html/index, object, metadata, companion, other.
URL_CLASSES = [
    # PyTorch input through download.pytorch.org
    ("dpo_index", "https://download.pytorch.org/whl/cpu/", "html"),
    ("dpo_pkg_index", "https://download.pytorch.org/whl/cpu/torch/", "html"),
    ("dpo_canonical_wheel", "https://download.pytorch.org/whl/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl", "object"),
    ("dpo_wheel_metadata", "https://download.pytorch.org/whl/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl.metadata", "metadata"),
    ("dpo_pytorch_wheels_index", "https://download.pytorch.org/pytorch-wheels/cpu/", "html"),
    ("dpo_pytorch_wheels_torch", "https://download.pytorch.org/pytorch-wheels/cpu/torch/", "html"),
    ("dpo_pytorch_wheels_wheel", "https://download.pytorch.org/pytorch-wheels/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl", "object"),
    ("dpo_pypi_packages_object", "https://download.pytorch.org/pypi-packages/00/05/filelock-4.2.9-py3-none-any.whl", "object"),
    ("dpo_pypi_packages_metadata", "https://download.pytorch.org/pypi-packages/00/05/filelock-4.2.9-py3-none-any.whl.metadata", "metadata"),
    ("dpo_whl_cu128_wheel", "https://download.pytorch.org/whl/cu128/torch-2.5.1%2Bcu128-cp311-cp311-linux_x86_64.whl", "object"),
    ("dpo_whl_cpu_no_slash", "https://download.pytorch.org/whl/cpu", "other"),
    ("dpo_uppercase", "https://download.pytorch.org/WHL/CPU/", "other"),
    ("dpo_other", "https://download.pytorch.org/other.txt", "other"),
    ("dpo_passthrough_endpoint", "https://download.pytorch.org/__passthrough", "other"),
    # mirror.sjtu.edu.cn input
    ("mirror_pytorch_index", "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/", "html"),
    ("mirror_pytorch_torch", "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/torch/", "html"),
    ("mirror_pytorch_wheel", "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl", "object"),
    ("mirror_pypi_packages", "https://mirror.sjtu.edu.cn/pypi-packages/00/05/filelock-4.2.9-py3-none-any.whl", "object"),
    ("mirror_pypi_packages_metadata", "https://mirror.sjtu.edu.cn/pypi-packages/00/05/filelock-4.2.9-py3-none-any.whl.metadata", "metadata"),
    ("mirror_root", "https://mirror.sjtu.edu.cn/", "other"),
    ("mirror_no_slash", "https://mirror.sjtu.edu.cn/pytorch-wheels", "other"),
    ("mirror_uppercase", "https://mirror.sjtu.edu.cn/Pytorch-Wheels/cpu/", "other"),
    ("dpo_index_query", "https://download.pytorch.org/whl/cpu/?fb_probe=1", "html"),
    ("mirror_index_query", "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/?fb_probe=1", "html"),
    # third input mirrors.huaweicloud.com pypi
    ("hw_simple", "https://mirrors.huaweicloud.com/repository/pypi/simple/requests/", "html"),
    ("hw_packages_object", "https://mirrors.huaweicloud.com/repository/pypi/packages/00/05/filelock-4.2.9-py3-none-any.whl", "object"),
    ("hw_packages_metadata", "https://mirrors.huaweicloud.com/repository/pypi/packages/00/05/filelock-4.2.9-py3-none-any.whl.metadata", "metadata"),
    ("hw_other_openeuler", "https://mirrors.huaweicloud.com/openeuler/openEuler-24.03-LTS/OS/x86_64/repodata/repomd.xml", "other"),
    ("hw_other_rustup", "https://mirrors.huaweicloud.com/rustup/dist/channel-rust-stable.toml", "other"),
    ("hw_uppercase_simple", "https://mirrors.huaweicloud.com/Repository/Pypi/simple/requests/", "html"),
    # Controls / helper sources (not fallback inputs after PR #3654)
    ("pypi_simple", "https://pypi.org/simple/requests/", "html"),
    ("pypi_packages", "https://pypi.org/packages/00/05/filelock-4.2.9-py3-none-any.whl", "object"),
    ("files_pythonhosted", "https://files.pythonhosted.org/packages/00/05/filelock-4.2.9-py3-none-any.whl", "object"),
    ("files_pythonhosted_metadata", "https://files.pythonhosted.org/packages/00/05/filelock-4.2.9-py3-none-any.whl.metadata", "metadata"),
    ("registry_npm", "https://registry.npmjs.org/lodash", "other"),
    ("go_proxy", "https://proxy.golang.org/github.com/x/y/@v/list", "other"),
    ("go_dev_json", "https://go.dev/dl/?mode=json", "other"),
    ("go_go_tarball", "https://go.dev/dl/go1.24.0.linux-amd64.tar.gz", "other"),
    ("conda_channel", "https://conda.anaconda.org/conda-forge/linux-64/repodata.json", "other"),
    ("conda_pkgs", "https://repo.anaconda.com/pkgs/main/linux-64/repodata.json", "other"),
    ("apt_ubuntu", "https://archive.ubuntu.com/ubuntu/dists/jammy/Release", "other"),
    ("apt_ports", "https://ports.ubuntu.com/ubuntu-ports/dists/jammy/Release", "other"),
    ("openeuler", "https://repo.openeuler.org/openEuler-24.03-LTS/OS/x86_64/repodata/repomd.xml", "other"),
    ("rust_manifest", "https://static.rust-lang.org/dist/channel-rust-stable.toml", "companion"),
    ("rust_manifest_sha256", "https://static.rust-lang.org/dist/channel-rust-stable.toml.sha256", "companion"),
    ("rust_dist_tarball", "https://static.rust-lang.org/dist/rust-1.0.0-x86_64-unknown-linux-gnu.tar.xz", "object"),
    ("rust_sh", "https://sh.rustup.rs", "other"),
    ("crates_index_config", "https://index.crates.io/config.json", "other"),
    ("crates_index_serde", "https://index.crates.io/se/rd/serde", "other"),
    ("crates_download", "https://static.crates.io/crates/serde/1.0.0/download", "object"),
    ("crates_canonical", "https://static.crates.io/crates/serde/serde-1.0.0.crate", "object"),
    ("github_archive", "https://github.com/owner/repo/archive/refs/heads/main.tar.gz", "other"),
    ("github_release", "https://github.com/owner/repo/releases/download/v1/file.bin", "other"),
    ("github_clone_info", "https://github.com/owner/repo/info/refs?service=git-upload-pack", "other"),
    ("github_push_info", "https://github.com/owner/repo/info/refs?service=git-receive-pack", "other"),
    ("github_upload_pack", "https://github.com/owner/repo/git-upload-pack", "other"),
    ("raw_github", "https://raw.githubusercontent.com/owner/repo/main/README.md", "other"),
    ("repo_hw_simple", "https://repo.huaweicloud.com/repository/pypi/simple/requests/", "html"),
    ("repo_hw_packages", "https://repo.huaweicloud.com/repository/pypi/packages/00/05/filelock-4.2.9-py3-none-any.whl", "object"),
    ("mirrors_ustc_simple", "https://mirrors.ustc.edu.cn/pypi/simple/requests/", "html"),
    ("mirror_nju_simple", "https://mirror.nju.edu.cn/pypi/web/simple/requests/", "html"),
    ("ftp_pytorch_index", "https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/", "html"),
    ("ftp_pytorch_wheel", "https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl", "object"),
    ("r2_pytorch_wheel", "https://download-r2.pytorch.org/whl/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl", "object"),
    # Cache-class coverage controls (non-fallback helper/direct sources).
    ("rustup_init", "https://mirrors.huaweicloud.com/rustup/rustup/dist/x86_64-unknown-linux-gnu/rustup-init", "object"),
    ("pytorch_pth", "https://download.pytorch.org/whl/cpu/model.pth", "object"),
    ("apt_deb", "https://archive.ubuntu.com/ubuntu/pool/main/x/x.deb", "object"),
    ("debian_release", "https://deb.debian.org/debian/dists/bookworm/Release", "other"),
    ("codeload_heads", "https://codeload.github.com/owner/repo/tar.gz/refs/heads/main", "other"),
    ("codeload_tags", "https://codeload.github.com/owner/repo/tar.gz/refs/tags/v1", "other"),
    ("github_tags", "https://github.com/owner/repo/archive/refs/tags/v1.0.tar.gz", "other"),
    ("tuna_simple", "https://mirrors.tuna.tsinghua.edu.cn/pypi/web/simple/requests/", "other"),
    ("npm_tgz", "https://registry.npmmirror.com/lodash/-/lodash-4.17.21.tgz", "other"),
    ("openeuler_rpm", "https://mirrors.huaweicloud.com/openeuler/openEuler-24.03-LTS/OS/x86_64/Packages/x.rpm", "other"),
    ("apt_byhash_object", "https://repo.huaweicloud.com/ubuntu/dists/jammy/main/binary-amd64/by-hash/SHA256/0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef", "object"),
]

URLS = [u for _, u, _ in URL_CLASSES]
CLASS_BY_ID = {i: (u, k) for i, u, k in URL_CLASSES}
CLASS_BY_URL = {u: i for i, u, _ in URL_CLASSES}

# Additional helper corpus URLs (to exercise helper branches / partition).
HELPER_EXTRA_URLS = [
    "https://golang.google.cn/dl/?mode=json",
    "https://files.pythonhosted.org/packages/a/b/c/foo.whl",
    "https://repo.anaconda.com/miniconda/Miniconda3-latest-Linux-x86_64.sh",
    "https://github.com/owner/repo/archive/refs/tags/v1.0.tar.gz",
]

HELPER_URLS = URLS + HELPER_EXTRA_URLS
HELPER_INDEX = {url: i for i, url in enumerate(HELPER_URLS)}

# HTML body template used to exercise sub_filter and link closure.
HTML_BODY = "\n".join([
    '<a href="https://download-r2.pytorch.org/whl/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl#sha256=1111111111111111111111111111111111111111111111111111111111111111">r2</a>',
    '<a href="https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl#sha256=2222222222222222222222222222222222222222222222222222222222222222">ftp</a>',
    '<a href="https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/torch-2.5.1%2Bcpu-cp311-cp311-linux_x86_64.whl#sha256=3333333333333333333333333333333333333333333333333333333333333333">mirror</a>',
    '<a href="/pypi-packages/00/05/filelock-4.2.9-py3-none-any.whl#sha256=4444444444444444444444444444444444444444444444444444444444444444">rootrel</a>',
    '<a href="https://files.pythonhosted.org/packages/00/05/filelock-4.2.9-py3-none-any.whl#sha256=5555555555555555555555555555555555555555555555555555555555555555">pypihosted</a>',
])

# Link forms observed on non-PyTorch tiers (2026-12-30 probes):
# - Huawei/USTC/NJU simple pages use root-relative ../../packages/... links.
# - pypi.org simple pages use absolute https://files.pythonhosted.org/... links.
REL_HTML_BODY = "\n".join([
    '<a href="../../packages/00/05/filelock-4.2.9-py3-none-any.whl#sha256=6666666666666666666666666666666666666666666666666666666666666666">relwhl</a>',
    '<a href="../../packages/00/05/filelock-4.2.9.tar.gz#sha256=7777777777777777777777777777777777777777777777777777777777777777">reltgz</a>',
])
PYPI_HTML_BODY = "\n".join([
    '<a href="https://files.pythonhosted.org/packages/00/05/filelock-4.2.9-py3-none-any.whl#sha256=8888888888888888888888888888888888888888888888888888888888888888">pypihosted</a>',
])

# Tier pages observed/probed (used for link-closure and sub_filter checks).
def html_body_for_host(host):
    if host in ("mirrors.huaweicloud.com", "repo.huaweicloud.com",
                "mirrors.ustc.edu.cn", "mirror.nju.edu.cn"):
        return REL_HTML_BODY
    if host == "pypi.org":
        return PYPI_HTML_BODY
    return HTML_BODY

# Metadata / companion fixture bytes (generic; W12 verifies real content).
METADATA_BODY = "Metadata-Version: 2.4\nName: demo\nVersion: 1.0\n"
SHA256_BODY = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  demo.zip\n"

# Status and redirect corpora.
ALL_STATUSES = [
    "200", "206", "301", "302", "303", "307", "308",
    "400", "401", "403", "404", "418", "429", "499",
    "500", "501", "502", "503", "504", "599",
]
FOLLOW_CODES = ["301", "302", "303", "307", "308"]
MIRROR_FALLBACK_CODES = [str(c) for c in range(400, 600) if c not in (418, 499)]
PYTORCH_FALLBACK_CODES = ["502", "503", "504"]
MIRROR_TRIGGER_SET = set(MIRROR_FALLBACK_CODES)
PYTORCH_TRIGGER_SET = set(PYTORCH_FALLBACK_CODES)
FOLLOW_CODE_SET = set(FOLLOW_CODES)
CODE_SET_MAP = {
    "mirror": MIRROR_TRIGGER_SET,
    "pytorch": PYTORCH_TRIGGER_SET,
    "follow": FOLLOW_CODE_SET,
}

WHITELIST_TARGETS = {
    "domestic": [
        "https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/x.whl",
        "https://s3.jcloud.sjtu.edu.cn/abc/pytorch-wheels/cpu/x.whl",
        "https://download-r2.pytorch.org/whl/cpu/x.whl",
        "https://download.pytorch.org/whl/cpu/x.whl",
        "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/x.whl",
    ],
    "hk": [
        "https://ftp.sjtu.edu.cn/pytorch-wheels/cpu/x.whl",
        "https://s3.jcloud.sjtu.edu.cn/abc/pytorch-wheels/cpu/x.whl",
        "https://download-r2.pytorch.org/whl/cpu/x.whl",
        "https://download.pytorch.org/whl/cpu/x.whl",
        "https://mirror.sjtu.edu.cn/pytorch-wheels/cpu/x.whl",
    ],
}
OUTSIDE_TARGETS = [
    "https://files.pythonhosted.org/packages/00/05/filelock-4.2.9-py3-none-any.whl",
    "https://pypi.org/simple/requests/",
    "https://evil.example/x.whl",
    "http://ftp.sjtu.edu.cn/pytorch-wheels/cpu/x.whl",
    "//ftp.sjtu.edu.cn/pytorch-wheels/cpu/x.whl",
    "https://ftp.sjtu.edu.cn:443/pytorch-wheels/cpu/x.whl",
    "relative/path.whl",
    "/pypi-packages/00/05/filelock.whl",
]
# Hosts that must be accepted by *all* follow regexes for a profile.
REQUIRED_FOLLOW_HOSTS = {
    "domestic": [
        "https://ftp.sjtu.edu.cn/x",
        "https://s3.jcloud.sjtu.edu.cn/x",
        "https://download-r2.pytorch.org/x",
        "https://download.pytorch.org/x",
    ],
    "hk": [
        "https://ftp.sjtu.edu.cn/x",
        "https://s3.jcloud.sjtu.edu.cn/x",
        "https://download-r2.pytorch.org/x",
        "https://download.pytorch.org/x",
        "https://mirror.sjtu.edu.cn/x",
    ],
}
# Hosts that must never appear in any fallback ACL.
FORBIDDEN_ACL_HOSTS = [
    "ftp.sjtu.edu.cn", "s3.jcloud.sjtu.edu.cn", "download-r2.pytorch.org",
    "repo.huaweicloud.com", "mirrors.ustc.edu.cn", "mirror.nju.edu.cn",
    "pypi.org", "files.pythonhosted.org", "rsproxy.cn", "proxy.golang.org",
    "goproxy.cn", "registry.npmjs.org", "registry.npmmirror.com",
    "conda.anaconda.org", "repo.anaconda.com", "archive.ubuntu.com",
    "ports.ubuntu.com", "repo.openeuler.org", "github.com",
    "raw.githubusercontent.com", "static.rust-lang.org", "sh.rustup.rs",
    "index.crates.io", "static.crates.io",
]

COMPANION_SUFFIXES = (".sha256", ".sha1", ".asc", ".sig", ".metadata")
EXTERNAL_LINK_HOSTS = ["files.pythonhosted.org"]
CACHE_EVIDENCE_URL_CLASSES = [
    "dpo_index", "dpo_canonical_wheel", "dpo_wheel_metadata", "dpo_pypi_packages_object",
    "dpo_pypi_packages_metadata", "mirror_pytorch_index", "mirror_pytorch_wheel",
    "mirror_pypi_packages", "mirror_pypi_packages_metadata", "hw_simple",
    "hw_packages_object", "hw_packages_metadata", "pypi_simple", "rust_manifest",
    "rust_manifest_sha256", "rust_dist_tarball", "crates_canonical", "apt_ubuntu",
    "openeuler", "repo_hw_simple", "mirrors_hw_openeuler" if False else "hw_other_openeuler",
]
