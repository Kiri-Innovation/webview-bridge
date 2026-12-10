from argparse import ArgumentParser
from pathlib import Path
from shutil import copy2, copytree, ignore_patterns
from subprocess import check_output

repo = Path(__file__).resolve().parents[2]
parser = ArgumentParser(description="Prepare disposable WebView smoke-test builds outside the repository.")
parser.add_argument("workspace", type=Path)
parser.add_argument("--esbuild", default="esbuild")
args = parser.parse_args()
out = args.workspace.resolve()
if out.is_relative_to(repo) or out.exists():
    parser.error("Choose a new workspace outside the repository.")

code = check_output([
    args.esbuild, "tests/webview/page.ts", "--bundle", "--target=safari15,chrome100", "--log-level=warning",
], cwd=repo, text=True)
out.mkdir(parents=True)
page = out / "page.html"
page.write_text('<!doctype html><meta charset="utf-8"><title>WebViewBridge smoke test</title>'
                '<body>Waiting for bridge<script>\n' + code.replace("</script", "<\\/script") + '</script>\n',
                encoding="utf-8")

copy2(repo / "Package.swift", out / "Package.swift")
for name in ("ios", "android"):
    copytree(repo / name, out / name, ignore=ignore_patterns(".build", ".swiftpm", ".gradle", "build", "local.properties"))
copytree(repo / "tests/fixtures", out / "tests/fixtures")
ios = out / "tests/webview/AppleWebViewSmoke"
copytree(repo / "tests/webview/ios", ios)
copy2(page, ios / "Tests/WebViewSmokeTests/page.html")
assets = out / "android/src/androidTest/assets"
assets.mkdir(parents=True)
copy2(page, assets / "page.html")
print(out)
