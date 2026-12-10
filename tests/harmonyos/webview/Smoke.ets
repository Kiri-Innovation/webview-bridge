import { JSON as ArkJSON, util } from '@kit.ArkTS';
import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { WebViewBridge } from 'webview_bridge';

const PAGE = 'https://bridge.test/index.html';
const PAYLOAD = '{"echo":["桥",null,42,true]}';
const TAG = 'WebViewBridgeSmoke';

@Entry
@Component
struct Smoke {
  @State status: string = 'Waiting for bridge';
  private readonly controller: webview.WebviewController = new webview.WebviewController();
  private bridge: WebViewBridge = new WebViewBridge(this.controller);
  private readonly bootstrap: ScriptItem = this.bridge.bootstrapScript();
  private html: string = '';

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext();
    if (context === undefined) throw new Error('Missing test ability context');
    const bytes = context.resourceManager.getRawFileContentSync('page.html');
    this.html = util.TextDecoder.create('utf-8').decodeToString(bytes);
    void this.run();
  }

  aboutToDisappear(): void { this.bridge.close(); }

  private async run(): Promise<void> {
    try {
      const first = await this.checkDocument(this.bridge);
      this.bridge.close();
      this.bridge = new WebViewBridge(this.controller);
      const reloaded = this.checkDocument(this.bridge);
      this.controller.loadUrl(PAGE);
      if (await reloaded === first) throw new Error('Reload did not create a new document');
      this.status = 'PASS: bidirectional calls and same-URL reload';
      hilog.info(0x0000, TAG, '%{public}s', this.status);
    } catch (error) {
      this.status = 'FAIL: ' + (error instanceof Error ? error.message : String(error));
      hilog.error(0x0000, TAG, '%{public}s', this.status);
    } finally {
      this.bridge.close();
    }
  }

  private async checkDocument(bridge: WebViewBridge): Promise<string> {
    bridge.register('native.echo', async value => value);
    let timer: number = -1;
    const checked = new Promise<string>(resolve => {
      bridge.on('page.checked', value => {
        if (typeof value === 'string' && value.length > 0) resolve(value);
      });
    });
    try {
      await bridge.initialize();
      const result = await bridge.call('page.echo', ArkJSON.parse(PAYLOAD));
      if (ArkJSON.stringify(result) !== PAYLOAD) throw new Error('Web echo changed the JSON value');
      return await Promise.race([checked, new Promise<string>((_, reject) => {
        timer = setTimeout(() => reject(new Error('Web did not verify the native echo')), 5_000);
      })]);
    } finally {
      clearTimeout(timer);
    }
  }

  build() {
    Column() {
      Text(this.status)
      Web({ src: PAGE, controller: this.controller })
        .layoutWeight(1)
        .javaScriptOnDocumentStart([this.bootstrap])
        .onPageEnd(() => this.bridge.offerPort())
        .onInterceptRequest(event => {
          const response = new WebResourceResponse();
          const isPage = event.request.getRequestUrl() === PAGE;
          response.setResponseData(isPage ? this.html : '');
          response.setResponseEncoding('UTF-8');
          response.setResponseMimeType('text/html');
          response.setResponseCode(isPage ? 200 : 404);
          response.setReasonMessage(isPage ? 'OK' : 'Not found');
          return response;
        })
    }.width('100%').height('100%')
  }
}
