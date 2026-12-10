import { JSON as ArkJSON, url } from '@kit.ArkTS';
import { webview } from '@kit.ArkWeb';
import { BridgeError, BridgeSession, BridgeTransport, WebViewBridgeOptions } from './BridgeSession';

/** @deprecated Use ArkWeb's native `ScriptItem` type directly. */
export type BootstrapScript = ScriptItem;

const PORT_MESSAGE = 'webViewBridgeHarmonyV1.port';

export function normalizeTrustedOrigin(raw: string): string | null {
  if (raw.length === 0) return null;
  let parsed: url.URL;
  try {
    parsed = url.URL.parseURL(raw);
  } catch (_) {
    return null;
  }
  if (parsed.username.length > 0 || parsed.password.length > 0 || parsed.search.length > 0 || parsed.hash.length > 0) {
    return null;
  }
  if (parsed.pathname.length > 0 && parsed.pathname !== '/') {
    return null;
  }
  const protocol = parsed.protocol.toLowerCase();
  const hostname = parsed.hostname.toLowerCase();
  if (protocol.length === 0 || hostname.length === 0) return null;
  const defaultPort = protocol === 'https:' ? '443' : protocol === 'http:' ? '80' : '';
  const port = parsed.port.length > 0 && parsed.port !== defaultPort ? ':' + parsed.port : '';
  return protocol + '//' + hostname + port;
}

function extractOrigin(rawUrl: string): string | null {
  if (rawUrl.length === 0) return null;
  let parsed: url.URL;
  try {
    parsed = url.URL.parseURL(rawUrl);
  } catch (_) {
    return null;
  }
  const protocol = parsed.protocol.toLowerCase();
  const hostname = parsed.hostname.toLowerCase();
  if (protocol.length === 0 || hostname.length === 0) return null;
  const defaultPort = protocol === 'https:' ? '443' : protocol === 'http:' ? '80' : '';
  const port = parsed.port.length > 0 && parsed.port !== defaultPort ? ':' + parsed.port : '';
  return protocol + '//' + hostname + port;
}

class ArkWebTransport implements BridgeTransport {
  private readonly controller: webview.WebviewController;
  private readonly trustedOrigin: string | null;
  private port?: webview.WebMessagePort;
  private receive?: (text: string) => void;

  constructor(controller: webview.WebviewController, trustedOrigin?: string) {
    this.controller = controller;
    if (trustedOrigin !== undefined) {
      const normalized = normalizeTrustedOrigin(trustedOrigin);
      if (normalized === null) {
        throw new BridgeError('INVALID_ARGUMENT', 'Invalid trustedOrigin');
      }
      this.trustedOrigin = normalized;
    } else {
      this.trustedOrigin = null;
    }
  }

  // Retain the native MessagePort at document start so late Web scripts never miss the port offer.
  bootstrapScript(): ScriptItem {
    const origin = this.trustedOrigin;
    const originGuard = origin !== null ? `if (location.origin !== ${ArkJSON.stringify(origin)}) return;` : '';
    const scriptRules: string[] = origin !== null ? [origin] : ['*'];
    return {
      scriptRules: scriptRules,
      script: `(() => {
        ${originGuard}
        const binding = {};
        window.__webViewBridgeHarmonyV1 = binding;
        const attach = event => {
          if (!event.isTrusted || event.source !== null || event.data !== '${PORT_MESSAGE}' || !event.ports[0]) return;
          window.removeEventListener('message', attach);
          binding.port = event.ports[0];
          if (binding.onPort) binding.onPort(binding.port);
        };
        window.addEventListener('message', attach);
      })();`
    };
  }

  hasPort(): boolean {
    return this.port !== undefined;
  }

  // Returns `'offered'` if posted, `'untrusted_origin'` if filtered out by `trustedOrigin`, or `'already_offered'`.
  offerPort(): string {
    if (this.port !== undefined) return 'already_offered';
    const targetOrigin = this.trustedOrigin;
    try {
      if (targetOrigin !== null) {
        const currentOrigin = extractOrigin(this.controller.getUrl());
        if (currentOrigin !== targetOrigin) return 'untrusted_origin';
      }
      const ports = this.controller.createWebMessagePorts();
      this.port = ports[0];
      this.port.onMessageEvent((message: webview.WebMessage): void => {
        if (typeof message === 'string') this.receive?.(message);
      });
      this.controller.postMessage(PORT_MESSAGE, [ports[1]], targetOrigin ?? '*');
      return 'offered';
    } catch (_) {
      throw new BridgeError('TRANSPORT_ERROR', 'Could not offer a port to the Web document');
    }
  }

  onMessage(receive: (text: string) => void): void {
    this.receive = receive;
  }

  send(text: string): void {
    const port = this.port;
    if (port === undefined) throw new BridgeError('TRANSPORT_ERROR', 'No receiving document');
    try { port.postMessageEvent(text); }
    catch (_) { throw new BridgeError('TRANSPORT_ERROR', 'Could not post to the Web document'); }
  }

  close(): void {
    this.receive = undefined;
    try { this.port?.close(); } catch (_) { /* Best-effort close on teardown. */ }
    this.port = undefined;
  }
}

/** A session for one ArkWeb document. A closed session cannot be initialized again. */
export class WebViewBridge extends BridgeSession {
  private readonly arkWeb: ArkWebTransport;

  /** Create before mounting the Web component. Call `close()` on replacement, reload, load failure, or teardown. */
  constructor(controller: webview.WebviewController, options?: WebViewBridgeOptions) {
    const transport = new ArkWebTransport(controller, options?.trustedOrigin);
    super(transport, options);
    this.arkWeb = transport;
  }

  /** Pass this script to `javaScriptOnDocumentStart` before loading the page. */
  bootstrapScript(): ScriptItem { return this.arkWeb.bootstrapScript(); }

  /** Call from `onPageEnd` to offer the ArkWeb message port to the document. Await `initialize()` for failures. */
  offerPort(): void {
    if (!this.isInitializing()) {
      this.emitDiagnostic('port_offer_skipped', undefined, undefined, undefined, undefined, 'not_initializing');
      return;
    }
    try {
      const outcome = this.arkWeb.offerPort();
      if (outcome === 'offered') {
        this.emitDiagnostic('port_offered');
      } else {
        this.emitDiagnostic('port_offer_skipped', undefined, undefined, undefined, undefined, outcome);
      }
    } catch (_) {
      const error = new BridgeError('TRANSPORT_ERROR', 'Could not offer a port to the Web document');
      this.emitDiagnostic('handshake_failed', undefined, undefined, undefined, error.code, 'offer_port_failed');
      this.end(error);
    }
  }
}
