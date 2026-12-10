#!/usr/bin/env python3
"""发布白名单自检：`Sources/Chord/*.swift` 必须全部在 publish.json 的白名单里。

为什么要有这一步：白名单是手维护的，新增源文件忘了登记，**本地构建一切正常**，
发布出去的公开仓却编译不过。历史上漏过三次（AppStatus、配置窗四件套、
MenuBarIcon + PermissionGuide），第三次还是"下次发布才会炸"的潜伏状态。

放在发布链路上而不是构建链路上：这是发布的契约，日常开发不该被它挡。
用法：`Scripts/check-publish-manifest.py [仓库根]`，退出码 0 = 齐全，1 = 有漏。
"""

import json
import os
import sys


def main() -> int:
    root = sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(
        os.path.dirname(os.path.abspath(__file__)))
    manifest_path = os.path.join(root, "Scripts", "publish.json")
    with open(manifest_path, encoding="utf-8") as handle:
        manifest = json.load(handle)

    # 白名单的真实语义（pubmirror README）：公开仓 `git ls-files` + `additionalFiles`；
    # `bootstrapFiles` **只在公开仓为空时**种一次，对已存在的公开仓不起作用。
    # 所以新文件必须进 additionalFiles——只加进 bootstrapFiles 等于没加，
    # 而且"清单里明明有"会给出假的安全感（2026-12-10 就这样漏了三个文件）。
    listed = set()
    for target in manifest.get("targets", []):
        listed |= set(target.get("additionalFiles", []))
        public_repo = os.path.expanduser(target.get("publicRepo", ""))
        tracked = set()
        if public_repo and os.path.isdir(os.path.join(public_repo, ".git")):
            import subprocess
            result = subprocess.run(["git", "-C", public_repo, "ls-files"],
                                    capture_output=True, text=True)
            if result.returncode == 0:
                tracked = set(result.stdout.split())
        listed |= tracked
        if not tracked:
            listed |= set(target.get("bootstrapFiles", []))

    source_dir = os.path.join(root, "Sources", "Chord")
    sources = sorted(
        "Sources/Chord/" + name
        for name in os.listdir(source_dir)
        if name.endswith(".swift")
    )
    missing = [path for path in sources if path not in listed]

    if missing:
        print("✗ publish.json 白名单漏了源文件，公开仓会编译失败：", file=sys.stderr)
        for path in missing:
            print("  - " + path, file=sys.stderr)
        return 1

    print("✓ 白名单覆盖全部 %d 个源文件" % len(sources))
    return 0


if __name__ == "__main__":
    sys.exit(main())
