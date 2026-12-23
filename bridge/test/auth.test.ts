import { describe, expect, test } from 'bun:test';
import { authorizeRequest, type AuthPolicy } from '../src/auth.ts';
import { parseConfig } from '../src/config.ts';
import { startBridgeServer } from '../src/server.ts';
import { BridgeError, redactSecrets } from '../src/types.ts';

const POLICY: AuthPolicy = {
  owner: 'nathan@example.com',
  allowedHosts: ['my-mac.example.ts.net'],
};

function makeReq(
  headers: Record<string, string>,
  method = 'GET',
  url = 'http://127.0.0.1:7460/api/health'
): Request {
  return new Request(url, { method, headers });
}

function expectDenied(fn: () => unknown, expectedCode: string): void {
  try {
    fn();
    throw new Error(`Expected BridgeError(${expectedCode}) but succeeded`);
  } catch (err) {
    expect(err).toBeInstanceOf(BridgeError);
    expect((err as BridgeError).status).toBe(403);
    expect((err as BridgeError).code).toBe(expectedCode);
  }
}

describe('auth matrix (herdr-phone discipline)', () => {
  test('allows bare loopback hosts for local simulator and Android emulator', () => {
    for (const host of [
      '127.0.0.1:7460',
      'localhost:7460',
      '[::1]:7460',
      '10.0.2.2:7460',
      'localhost',
    ]) {
      const res = authorizeRequest(makeReq({ host }), POLICY, '127.0.0.1');

      expect(res.allowed).toBe(true);
      expect(res.identity).toBeNull();
      expect(res.viaProxy).toBe(false);
    }

    const ipv6 = authorizeRequest(makeReq({ host: '[::1]:7460' }), POLICY, '::1');

    expect(ipv6.allowed).toBe(true);
  });

  test('rejects ANY X-Forwarded-* or Forwarded header without Tailscale-User-Login', () => {
    const headersToTest = [
      'X-Forwarded-For',
      'X-Forwarded-Host',
      'X-Forwarded-Proto',
      'X-Forwarded-Port',
      'X-Forwarded-Server',
      'Forwarded',
    ];

    for (const header of headersToTest) {
      expectDenied(
        () =>
          authorizeRequest(
            makeReq({ host: '127.0.0.1:7460', [header]: '100.64.0.9' }),
            POLICY,
            '127.0.0.1'
          ),
        'auth_required'
      );
    }
  });

  test('rejects non-loopback peer without Tailscale-User-Login', () => {
    expectDenied(
      () => authorizeRequest(makeReq({ host: '127.0.0.1:7460' }), POLICY, '192.168.1.44'),
      'auth_required'
    );
  });

  test('rejects tailnet Host on loopback when Tailscale-User-Login is missing (tagged node)', () => {
    expectDenied(
      () => authorizeRequest(makeReq({ host: 'my-mac.example.ts.net:8460' }), POLICY, '127.0.0.1'),
      'auth_required'
    );
  });

  test('allows proxied tailnet request with matching Tailscale-User-Login (case-insensitive)', () => {
    const res = authorizeRequest(
      makeReq({
        host: 'my-mac.example.ts.net:8460',
        'x-forwarded-for': '100.64.0.12',
        'x-forwarded-proto': 'https',
        'tailscale-user-login': 'Nathan@Example.com',
      }),
      POLICY,
      '127.0.0.1'
    );

    expect(res.allowed).toBe(true);
    expect(res.identity).toBe('nathan@example.com');
    expect(res.viaProxy).toBe(true);
  });

  test('rejects mismatched Tailscale-User-Login with 403 forbidden_user', () => {
    expectDenied(
      () =>
        authorizeRequest(
          makeReq({
            host: 'my-mac.example.ts.net:8460',
            'x-forwarded-for': '100.64.0.12',
            'tailscale-user-login': 'intruder@example.com',
          }),
          POLICY,
          '127.0.0.1'
        ),
      'forbidden_user'
    );

    expectDenied(
      () =>
        authorizeRequest(
          makeReq({
            host: '127.0.0.1:7460',
            'tailscale-user-login': 'intruder@example.com',
          }),
          POLICY,
          '127.0.0.1'
        ),
      'forbidden_user'
    );
  });

  test('enforces Host and Origin allowlist strictly', () => {
    expectDenied(
      () => authorizeRequest(makeReq({ host: 'evil.example.com' }), POLICY, '127.0.0.1'),
      'origin_denied'
    );
    expectDenied(
      () =>
        authorizeRequest(
          makeReq({ host: '127.0.0.1:7460', origin: 'https://evil.example.com' }),
          POLICY,
          '127.0.0.1'
        ),
      'origin_denied'
    );
    expectDenied(
      () =>
        authorizeRequest(makeReq({ host: '127.0.0.1:7460', origin: 'null' }), POLICY, '127.0.0.1'),
      'origin_denied'
    );
    expectDenied(
      () =>
        authorizeRequest(
          makeReq({ host: '127.0.0.1:7460', origin: 'ftp://127.0.0.1:7460' }),
          POLICY,
          '127.0.0.1'
        ),
      'origin_denied'
    );

    const okOrigin = authorizeRequest(
      makeReq({
        host: 'my-mac.example.ts.net:8460',
        origin: 'https://my-mac.example.ts.net:8460',
        'x-forwarded-for': '100.64.0.12',
        'tailscale-user-login': 'nathan@example.com',
      }),
      POLICY,
      '127.0.0.1'
    );

    expect(okOrigin.allowed).toBe(true);
  });

  test('H1: rejects forged Tailscale-User-Login from non-loopback peer, missing peer, or unproxied tailnet host', () => {
    // Non-loopback peer with forged owner header (both without and with X-Forwarded-For).
    expectDenied(
      () =>
        authorizeRequest(
          makeReq({
            host: 'localhost:7460',
            'tailscale-user-login': 'nathan@example.com',
          }),
          POLICY,
          '192.168.1.50'
        ),
      'auth_required'
    );
    expectDenied(
      () =>
        authorizeRequest(
          makeReq({
            host: 'my-mac.example.ts.net:8460',
            'x-forwarded-for': '100.64.0.12',
            'tailscale-user-login': 'nathan@example.com',
          }),
          POLICY,
          '192.168.1.50'
        ),
      'auth_required'
    );

    // Missing (undefined / null) peerAddress fails closed rather than defaulting to 127.0.0.1.
    expectDenied(
      () => authorizeRequest(makeReq({ host: '127.0.0.1:7460' }), POLICY, undefined),
      'auth_required'
    );
    expectDenied(
      () => authorizeRequest(makeReq({ host: '127.0.0.1:7460' }), POLICY, null),
      'auth_required'
    );
    expectDenied(
      () =>
        authorizeRequest(
          makeReq({
            host: 'my-mac.example.ts.net:8460',
            'x-forwarded-for': '100.64.0.12',
            'tailscale-user-login': 'nathan@example.com',
          }),
          POLICY,
          undefined
        ),
      'auth_required'
    );

    // Loopback peer WITHOUT forwarded headers cannot trust Tailscale-User-Login for tailnet Host.
    expectDenied(
      () =>
        authorizeRequest(
          makeReq({
            host: 'my-mac.example.ts.net:8460',
            'tailscale-user-login': 'nathan@example.com',
          }),
          POLICY,
          '127.0.0.1'
        ),
      'auth_required'
    );

    // Unproxied loopback request ignores matching Tailscale-User-Login for identity elevation.
    const bareLoopback = authorizeRequest(
      makeReq({
        host: '127.0.0.1:7460',
        'tailscale-user-login': 'nathan@example.com',
      }),
      POLICY,
      '127.0.0.1'
    );

    expect(bareLoopback).toEqual({ allowed: true, identity: null, viaProxy: false });
  });

  test('H2: enforces exact host:port Origin matching (with 80/443 normalization) and Sec-Fetch-Site', () => {
    // Cross-port / cross-loopback-alias Origin attacks must be denied.
    for (const [host, origin] of [
      ['127.0.0.1:7460', 'http://localhost:5173'],
      ['localhost:7460', 'http://localhost:5173'],
      ['127.0.0.1:7460', 'http://127.0.0.1:5173'],
      ['127.0.0.1:7460', 'http://localhost:7460'],
      ['127.0.0.1:7460', 'http://10.0.2.2:7460'],
      ['localhost:7460', 'http://localhost'],
      ['localhost:80', 'https://localhost'],
      ['my-mac.example.ts.net:8460', 'https://my-mac.example.ts.net:9999'],
      ['my-mac.example.ts.net:443', 'http://my-mac.example.ts.net'],
      ['127.0.0.1:7460', 'http://127.0.0.1:7460/path'],
      ['127.0.0.1:7460', 'http://user@127.0.0.1:7460'],
      ['127.0.0.1:7460', ''],
    ] as const) {
      expectDenied(
        () =>
          authorizeRequest(
            makeReq({
              host,
              origin,
              ...(host.includes('ts.net')
                ? {
                    'x-forwarded-for': '100.64.0.12',
                    'tailscale-user-login': 'nathan@example.com',
                  }
                : {}),
            }),
            POLICY,
            '127.0.0.1'
          ),
        'origin_denied'
      );
    }

    // Valid exact host:port and normalized default port 80 / 443 Origins pass.
    expect(
      authorizeRequest(
        makeReq({ host: '127.0.0.1:7460', origin: 'http://127.0.0.1:7460' }),
        POLICY,
        '127.0.0.1'
      ).allowed
    ).toBe(true);
    expect(
      authorizeRequest(
        makeReq({ host: 'localhost:80', origin: 'http://localhost' }),
        POLICY,
        '127.0.0.1'
      ).allowed
    ).toBe(true);
    expect(
      authorizeRequest(
        makeReq({ host: 'localhost', origin: 'http://localhost:80' }),
        POLICY,
        '127.0.0.1'
      ).allowed
    ).toBe(true);
    expect(
      authorizeRequest(
        makeReq({
          host: 'my-mac.example.ts.net:443',
          origin: 'https://my-mac.example.ts.net',
          'x-forwarded-for': '100.64.0.12',
          'tailscale-user-login': 'nathan@example.com',
        }),
        { owner: 'nathan@example.com', allowedHosts: ['my-mac.example.ts.net:443'] },
        '127.0.0.1'
      ).allowed
    ).toBe(true);

    // Sec-Fetch-Site: cross-site rejected on all methods.
    for (const method of ['GET', 'POST', 'PATCH', 'DELETE']) {
      expectDenied(
        () =>
          authorizeRequest(
            makeReq({ host: '127.0.0.1:7460', 'sec-fetch-site': 'cross-site' }, method),
            POLICY,
            '127.0.0.1'
          ),
        'origin_denied'
      );
    }

    // Sec-Fetch-Site: same-site rejected on mutating verbs when Origin is absent or mismatched.
    for (const method of ['POST', 'PATCH', 'DELETE']) {
      expectDenied(
        () =>
          authorizeRequest(
            makeReq({ host: '127.0.0.1:7460', 'sec-fetch-site': 'same-site' }, method),
            POLICY,
            '127.0.0.1'
          ),
        'origin_denied'
      );
    }

    // Same-site GET without Origin and same-site POST with exact matching Origin are allowed.
    expect(
      authorizeRequest(
        makeReq({ host: '127.0.0.1:7460', 'sec-fetch-site': 'same-site' }, 'GET'),
        POLICY,
        '127.0.0.1'
      ).allowed
    ).toBe(true);
    expect(
      authorizeRequest(
        makeReq(
          {
            host: '127.0.0.1:7460',
            origin: 'http://127.0.0.1:7460',
            'sec-fetch-site': 'same-site',
          },
          'POST'
        ),
        POLICY,
        '127.0.0.1'
      ).allowed
    ).toBe(true);

    // Native apps / curl send no Sec-Fetch-Site and no Origin.
    expect(
      authorizeRequest(makeReq({ host: '127.0.0.1:7460' }, 'POST'), POLICY, '127.0.0.1').allowed
    ).toBe(true);
  });

  test('H2 & M6: server.ts rejects CORS-simple text/plain;application/json, cross-port Origin, and invalid create labels', async () => {
    const config = parseConfig(['--demo', '--port', '0', '--owner', 'nathan@example.com']);
    const running = await startBridgeServer(config);

    try {
      const badCt = await fetch(`${running.url}/api/sessions`, {
        method: 'POST',
        headers: { 'content-type': 'text/plain;application/json' },
        body: JSON.stringify({ preset: 'shell' }),
      });

      expect(badCt.status).toBe(400);
      expect(((await badCt.json()) as { error: { code: string } }).error.code).toBe(
        'invalid_request'
      );

      const badOrigin = await fetch(`${running.url}/api/sessions`, {
        method: 'POST',
        headers: {
          origin: 'http://localhost:5173',
          'content-type': 'application/json',
        },
        body: JSON.stringify({ preset: 'shell' }),
      });

      expect(badOrigin.status).toBe(403);
      expect(((await badOrigin.json()) as { error: { code: string } }).error.code).toBe(
        'origin_denied'
      );

      const badLabelLen = await fetch(`${running.url}/api/sessions`, {
        method: 'POST',
        headers: { 'content-type': 'application/json; charset=utf-8' },
        body: JSON.stringify({ label: 'x'.repeat(129) }),
      });

      expect(badLabelLen.status).toBe(400);

      const badLabelCtrl = await fetch(`${running.url}/api/sessions`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ label: 'ok\x1b[31m' }),
      });

      expect(badLabelCtrl.status).toBe(400);

      const validResp = await fetch(`${running.url}/api/sessions`, {
        method: 'POST',
        headers: { 'content-type': 'application/json; charset=utf-8' },
        body: JSON.stringify({ label: '  safe-label  ', preset: 'shell' }),
      });

      expect(validResp.status).toBe(200);
      const created = (await validResp.json()) as { sessionId: string };

      const badWinLabel = await fetch(
        `${running.url}/api/sessions/${encodeURIComponent(created.sessionId)}/windows`,
        {
          method: 'POST',
          headers: { 'content-type': 'application/json' },
          body: JSON.stringify({ label: 'line1\nline2' }),
        }
      );

      expect(badWinLabel.status).toBe(400);
    } finally {
      await running.stop();
    }
  });

  test('GET /api/health returns JSON 403 (never redirect) on auth failure', async () => {
    const config = parseConfig(['--demo', '--port', '0', '--owner', 'nathan@example.com']);
    const running = await startBridgeServer(config);

    try {
      const resp = await fetch(`${running.url}/api/health`, {
        redirect: 'manual',
        headers: { 'x-forwarded-for': '100.64.0.5' },
      });

      expect(resp.status).toBe(403);
      expect(resp.headers.get('location')).toBeNull();
      const body = (await resp.json()) as { ok: boolean; error: { code: string } };

      expect(body.ok).toBe(false);
      expect(body.error.code).toBe('auth_required');
    } finally {
      await running.stop();
    }
  });

  test('redacts tokens, API keys, and JWTs', () => {
    const sample =
      'Authorization: Bearer supersecret_token_12345 sk-ant-abcdefghijklmnop ghp_1234567890abcdef123456 xoxb-1234567890-abcdef reconnect_token=rt_secret_987654321';
    const redacted = redactSecrets(sample);

    expect(redacted).not.toContain('supersecret_token_12345');
    expect(redacted).not.toContain('sk-ant-abcdefghijklmnop');
    expect(redacted).not.toContain('ghp_1234567890abcdef123456');
    expect(redacted).not.toContain('xoxb-1234567890-abcdef');
    expect(redacted).not.toContain('rt_secret_987654321');
  });

  // 2026-12-11, a reply about heat pumps on the Stream tab read "The cycle follows from basic
  // [REDACTED].": the Basic-auth pattern ignores case and took the next word for a credential.
  test('leaves prose that only sounds like an auth scheme', () => {
    const prose = [
      'The cycle follows from basic thermodynamics.',
      'Basic Authentication is off by default.',
      'It sends a bearer credential. Bearer authentication needs TLS.',
      'BASIC PRINCIPLES apply.',
    ];

    for (const line of prose) {
      expect(redactSecrets(line)).toBe(line);
    }
  });

  test('still redacts real Basic and Bearer credentials, in any case', () => {
    const basic = redactSecrets('Authorization: Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ==');
    const lower = redactSecrets('curl -H "authorization: bearer abcDEF123456.xyz"');
    const letters = redactSecrets('Authorization: Basic dXNlcjpwYXNz');

    expect(basic).toBe('Authorization: Basic [REDACTED]');
    expect(lower).toBe('curl -H "authorization: bearer [REDACTED]"');
    expect(letters).toBe('Authorization: Basic [REDACTED]');
  });
});
