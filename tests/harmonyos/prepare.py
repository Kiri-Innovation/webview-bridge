from argparse import ArgumentParser
from json import dumps, loads
from pathlib import Path
from shutil import copy2, copytree


repo = Path(__file__).resolve().parents[2]
bundle_name = "com.kiri.webviewbridge.tests"
parser = ArgumentParser(description="Prepare or sync a HarmonyOS device-test workspace outside the repository.")
parser.add_argument("workspace", type=Path)
parser.add_argument("--sync", action="store_true", help="Refresh the HAR and fixtures without changing app signing.")
parser.add_argument("--webview-page", type=Path, help="Install the ArkWeb smoke-test entry and its bundled HTML fixture.")
args = parser.parse_args()
out = args.workspace.resolve()
if out.is_relative_to(repo):
    parser.error("Choose a workspace outside the repository.")
if args.webview_page is not None and not args.webview_page.is_file():
    parser.error("Build the WebView smoke-test page first.")


def write(path, content):
    target = out / path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")


def config(path, data):
    write(path, dumps(data, indent=2) + "\n")


def copy_webview_test(html):
    src = repo / "tests/harmonyos/webview"
    entry = out / "entry/src/main"
    copy2(src / "EntryAbility.ets", entry / "ets/EntryAbility.ets")
    pages = entry / "ets/pages"
    pages.mkdir(parents=True, exist_ok=True)
    copy2(src / "Smoke.ets", pages / "Smoke.ets")
    rawfile = entry / "resources/rawfile"
    rawfile.mkdir(parents=True, exist_ok=True)
    copy2(html, rawfile / "page.html")
    config("entry/src/main/resources/base/profile/main_pages.json", {"src": ["pages/Smoke"]})
    module_path = "entry/src/main/module.json5"
    manifest = loads((out / module_path).read_text(encoding="utf-8"))
    manifest["module"].update(pages="$profile:main_pages", requestPermissions=[{"name": "ohos.permission.INTERNET"}])
    manifest["module"]["abilities"][0]["exported"] = True
    config(module_path, manifest)


module = out / "harmonyos"
source = repo / "harmonyos/src"
fixture = Path("ohosTest/resources/rawfile/responses.json")
if args.sync:
    app_config = out / "AppScope/app.json5"
    if not app_config.is_file() or not module.is_dir() or loads(app_config.read_text(encoding="utf-8"))["app"]["bundleName"] != bundle_name:
        parser.error("Sync requires an existing test workspace created by this script.")
    extra = [path.relative_to(module / "src") for path in (module / "src").rglob("*") if path.is_file()]
    stale = [path for path in extra if path != fixture and not (source / path).is_file()]
    if stale:
        parser.error("Remove or move stale files from the generated harmonyos/src before syncing: " + ", ".join(map(str, stale)))
else:
    out.mkdir(parents=True, exist_ok=False)

copytree(source, module / "src", dirs_exist_ok=args.sync)
for name in ("Index.ets", "build-profile.json5", "hvigorfile.ts", "oh-package.json5"):
    copy2(repo / "harmonyos" / name, module / name)
resource = module / "src" / fixture
resource.parent.mkdir(parents=True, exist_ok=True)
copy2(repo / "tests/fixtures/responses.json", resource)

if args.sync:
    if args.webview_page is not None:
        copy_webview_test(args.webview_page)
    print(out)
    raise SystemExit(0)

model = "5.0.1"
config("oh-package.json5", {"modelVersion": model, "dependencies": {}, "devDependencies": {"@ohos/hypium": "1.0.25"}})
config("hvigor/hvigor-config.json5", {"modelVersion": model, "dependencies": {}})
write("hvigorfile.ts", "import { appTasks } from '@ohos/hvigor-ohos-plugin';\nexport default { system: appTasks, plugins: [] };\n")
config("AppScope/app.json5", {"app": {"bundleName": bundle_name, "vendor": "KIRI", "versionCode": 1, "versionName": "0.1.0", "label": "$string:app_name", "icon": "$media:icon"}})
config("AppScope/resources/base/element/string.json", {"string": [{"name": "app_name", "value": "WebViewBridge Tests"}]})
config("AppScope/resources/base/element/color.json", {"color": [{"name": "start_window_background", "value": "#FFFFFF"}]})
write("AppScope/resources/base/media/icon.svg", '<svg xmlns="http://www.w3.org/2000/svg" width="64" height="64"><rect width="64" height="64" fill="#2463EB"/></svg>\n')
config("build-profile.json5", {
    "app": {
        "signingConfigs": [],
        "products": [{"name": "default", "runtimeOS": "HarmonyOS", "compatibleSdkVersion": "6.0.1(21)", "targetSdkVersion": "6.0.1(21)"}],
        "buildModeSet": [{"name": "debug"}],
    },
    "modules": [
        {"name": "entry", "srcPath": "./entry", "targets": [{"name": "default", "applyToProducts": ["default"]}]},
        {"name": "webview_bridge", "srcPath": "./harmonyos"},
    ],
})
config("entry/build-profile.json5", {"apiType": "stageMode", "targets": [{"name": "default"}]})
config("entry/oh-package.json5", {"name": "entry", "version": "0.1.0", "dependencies": {"webview_bridge": "file:../harmonyos"}})
write("entry/hvigorfile.ts", "import { hapTasks } from '@ohos/hvigor-ohos-plugin';\nexport default { system: hapTasks, plugins: [] };\n")
config("entry/src/main/module.json5", {"module": {
    "name": "entry", "type": "entry", "mainElement": "EntryAbility", "deviceTypes": ["default", "tablet"],
    "deliveryWithInstall": True, "installationFree": False,
    "abilities": [{
        "name": "EntryAbility", "srcEntry": "./ets/EntryAbility.ets", "exported": False,
        "startWindowIcon": "$media:icon", "startWindowBackground": "$color:start_window_background",
    }],
}})
write("entry/src/main/ets/EntryAbility.ets", "import { UIAbility } from '@kit.AbilityKit';\nexport default class EntryAbility extends UIAbility {}\n")
if args.webview_page is not None:
    copy_webview_test(args.webview_page)
print(out)
