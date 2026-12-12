// Tailscale Serve + loopback Host/Origin authentication policy (matches herdr-phone + protocol.md).

import { BridgeError } from './types.ts';

export interface AuthPolicy {
  owner: string | null;
  allowedHosts: readonly string[];
}

export interface AuthResult {
  allowed: true;
  identity: string | null;
  viaProxy: boolean;
}

const LOOPBACK_HOSTNAMES = new Set(['127.0.0.1', 'localhost', '::1', '[::1]', '10.0.2.2']);
const LOOPBACK_PEERS = new Set(['127.0.0.1', '::1', '::ffff:127.0.0.1']);

interface ParsedHost {
  hostWithPort: string;
  hostname: string;
  port: string | null;
}

export function parseHostHeader(raw: string | null): ParsedHost | null {
  if (!raw) {
    return null;
  }

  const trimmed = raw.trim().toLowerCase();

  if (trimmed.length === 0 || /[\s/@\\]/.test(trimmed)) {
    return null;
  }

  if (trimmed.startsWith('[')) {
    const close = trimmed.indexOf(']');

    if (close <= 1) {
      return null;
    }

    const inner = trimmed.slice(0, close + 1);
    const rest = trimmed.slice(close + 1);

    if (rest.length === 0) {
      return { hostWithPort: inner, hostname: inner, port: null };
    }

    if (!/^:\d{1,5}$/.test(rest)) {
      return null;
    }

    const port = rest.slice(1);
    const portNum = Number(port);

    if (portNum < 1 || portNum > 65535) {
      return null;
    }

    return { hostWithPort: `${inner}:${port}`, hostname: inner, port };
  }

  const colon = trimmed.indexOf(':');

  if (colon === -1) {
    return { hostWithPort: trimmed, hostname: trimmed, port: null };
  }

  // Reject unbracketed IPv6 or malformed multi-colon hosts.
  if (trimmed.indexOf(':', colon + 1) !== -1) {
    return null;
  }

  const hostname = trimmed.slice(0, colon);
  const port = trimmed.slice(colon + 1);

  if (hostname.length === 0 || !/^\d{1,5}$/.test(port)) {
    return null;
  }

  const portNum = Number(port);

  if (portNum < 1 || portNum > 65535) {
    return null;
  }

  return { hostWithPort: `${hostname}:${port}`, hostname, port };
}

function isLoopbackHostname(hostname: string): boolean {
  return LOOPBACK_HOSTNAMES.has(hostname.toLowerCase());
}

export function isLoopbackPeer(peerAddress: string | null | undefined): boolean {
  if (!peerAddress) {
    return false;
  }

  const normalized = peerAddress.trim().toLowerCase();

  if (LOOPBACK_PEERS.has(normalized)) {
    return true;
  }

  return normalized.startsWith('127.');
}

function isHostAllowed(parsed: ParsedHost, allowedHosts: readonly string[]): boolean {
  if (isLoopbackHostname(parsed.hostname)) {
    return true;
  }

  for (const rawEntry of allowedHosts) {
    const entry = rawEntry.trim().toLowerCase();

    if (entry.length === 0) {
      continue;
    }

    if (entry === parsed.hostWithPort) {
      return true;
    }

    // Bare hostname allowlist entries permit any port.
    const entryParsed = parseHostHeader(entry);

    if (entryParsed && entryParsed.port === null && entryParsed.hostname === parsed.hostname) {
      return true;
    }
  }

  return false;
}

export function hasForwardedHeaders(headers: Headers): boolean {
  let found = false;

  headers.forEach((_value, key) => {
    const lower = key.toLowerCase();

    if (lower.startsWith('x-forwarded-') || lower === 'forwarded') {
      found = true;
    }
  });

  return found;
}

function defaultPortForProtocol(protocol: string): string {
  return protocol === 'https:' ? '443' : '80';
}

function normalizeHostPort(parsed: ParsedHost, defaultPort: string): string {
  const port = parsed.port ?? defaultPort;

  return `${parsed.hostname}:${port}`;
}

function validateOrigin(
  origin: string,
  parsedHost: ParsedHost,
  allowedHosts: readonly string[]
): boolean {
  if (!URL.canParse(origin)) {
    return false;
  }

  const parsedUrl = new URL(origin);

  if (parsedUrl.protocol !== 'http:' && parsedUrl.protocol !== 'https:') {
    return false;
  }

  if (
    parsedUrl.username !== '' ||
    parsedUrl.password !== '' ||
    parsedUrl.pathname !== '/' ||
    parsedUrl.search !== '' ||
    parsedUrl.hash !== ''
  ) {
    return false;
  }

  const originHost = parseHostHeader(parsedUrl.host);

  if (!originHost) {
    return false;
  }

  const defaultPort = defaultPortForProtocol(parsedUrl.protocol);
  const normalizedOrigin = normalizeHostPort(originHost, defaultPort);
  const normalizedHost = normalizeHostPort(parsedHost, defaultPort);

  if (normalizedOrigin !== normalizedHost) {
    return false;
  }

  return (
    isHostAllowed(originHost, allowedHosts) ||
    isHostAllowed(
      {
        hostWithPort: normalizedOrigin,
        hostname: originHost.hostname,
        port: originHost.port ?? defaultPort,
      },
      allowedHosts
    )
  );
}

/**
 * Throws BridgeError (403 origin_denied | auth_required | forbidden_user) if request is denied.
 * Never logs or echoes credentials, and never triggers redirects.
 */
export function authorizeRequest(
  request: Request,
  policy: AuthPolicy,
  peerAddress: string | null | undefined
): AuthResult {
  const hostHeader = request.headers.get('host');
  const parsedHost = parseHostHeader(hostHeader);

  if (!parsedHost || !isHostAllowed(parsedHost, policy.allowedHosts)) {
    throw new BridgeError('origin_denied', 'Host header is not in the allowlist.');
  }

  const origin = request.headers.get('origin');
  let originValid = false;

  // `Origin: null` or empty Origin header explicitly sent by sandboxed frames.
  if (origin === '') {
    throw new BridgeError('origin_denied', 'Empty Origin header is not allowed.');
  }

  if (origin !== null) {
    originValid = validateOrigin(origin, parsedHost, policy.allowedHosts);

    if (!originValid) {
      throw new BridgeError('origin_denied', 'Origin header does not match allowed Host.');
    }
  }

  const secFetchSite = request.headers.get('sec-fetch-site')?.trim().toLowerCase() || null;

  if (secFetchSite === 'cross-site') {
    throw new BridgeError('origin_denied', 'Cross-site requests are not allowed.');
  }

  const method = request.method.toUpperCase();
  const isMutating = method === 'POST' || method === 'PATCH' || method === 'DELETE';

  if (isMutating && secFetchSite === 'same-site' && !originValid) {
    throw new BridgeError(
      'origin_denied',
      'Same-site mutating requests require an Origin matching the Host header.'
    );
  }

  const forwarded = hasForwardedHeaders(request.headers);
  const loopbackPeer = isLoopbackPeer(peerAddress);
  const tailscaleLogin = request.headers.get('tailscale-user-login')?.trim() || null;
  const expectedOwner = policy.owner?.trim().toLowerCase() || null;

  // Never accept direct non-loopback (or missing) peer connections, even with forged headers.
  if (!loopbackPeer) {
    throw new BridgeError(
      'auth_required',
      'Tailscale-User-Login header is only accepted from a local loopback proxy.'
    );
  }

  // Reject mismatched Tailscale-User-Login whenever present on loopback.
  if (
    tailscaleLogin !== null &&
    expectedOwner !== null &&
    tailscaleLogin.toLowerCase() !== expectedOwner
  ) {
    throw new BridgeError('forbidden_user', 'Tailscale user is not authorized for this bridge.');
  }

  // Trust Tailscale-User-Login strictly when proxied over loopback (loopbackPeer && forwarded).
  if (forwarded) {
    if (tailscaleLogin === null) {
      throw new BridgeError(
        'auth_required',
        'Tailscale-User-Login header is required for remote or proxied requests.'
      );
    }

    return {
      allowed: true,
      identity: tailscaleLogin.toLowerCase(),
      viaProxy: true,
    };
  }

  // Non-loopback Host without forwarded proxy headers and Tailscale-User-Login.
  if (!isLoopbackHostname(parsedHost.hostname)) {
    throw new BridgeError(
      'auth_required',
      'Tailscale-User-Login header is required for tailnet host requests.'
    );
  }

  return {
    allowed: true,
    identity: null,
    viaProxy: false,
  };
}
