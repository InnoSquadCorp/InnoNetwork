import { NetworkError, isAbortError, throwIfRequestAborted, urlForErrorMessage } from "./network-error.js";
import { NetworkDataResponse } from "./network-response.js";

/** Native fetch input accepted by a network session. */
export type NetworkInput = string | Request | URL;

/** Injectable fetch shape for browsers, workers, Node, and deterministic tests. */
export type FetchFunction = (input: NetworkInput, init?: RequestInit) => Promise<Response>;

/** URLSession-shaped buffered request boundary. */
export interface NetworkSession {
  /**
   * Executes a native fetch request and buffers its response.
   *
   * HTTP 4xx and 5xx statuses resolve normally. Call `requireSuccessful()` only when the
   * application contract defines non-2xx as an error.
   */
  data(input: NetworkInput, init?: RequestInit): Promise<NetworkDataResponse>;
}

/** Executes native Fetch requests without buffering their response bodies. */
export interface StreamingNetworkSession {
  /**
   * Returns the native response after headers arrive.
   *
   * The caller owns body consumption and cancellation through the request's `AbortSignal`.
   */
  open(input: NetworkInput, init?: RequestInit): Promise<Response>;
}

/** Construction policy for `FetchNetworkSession`. */
export interface FetchNetworkSessionOptions {
  /** Base URL used only for string inputs. Include a trailing slash for directory semantics. */
  readonly baseUrl?: string | URL;
  /** Fetch implementation. Defaults to `globalThis.fetch`. */
  readonly fetch?: FetchFunction;
  /** Headers applied before request-specific headers. */
  readonly defaultHeaders?: NonNullable<RequestInit["headers"]>;
  /**
   * Scope for `defaultHeaders`.
   *
   * The safe default applies them only to the configured base URL origin and disables automatic
   * redirect following for requests that receive them. Use `all` only when every initial and
   * redirected destination accepted by this session is trusted to receive the same headers.
   */
  readonly defaultHeaderPolicy?: "same-origin" | "all";
  /** Buffered response ceiling. Use `null` to opt into unbounded buffering. */
  readonly maxResponseBodyBytes?: number | null;
}

/** A thin, React-agnostic session backed directly by the platform Fetch API. */
export class FetchNetworkSession implements NetworkSession, StreamingNetworkSession {
  public static readonly defaultMaxResponseBodyBytes = 10 * 1024 * 1024;

  readonly #baseUrl: URL | undefined;
  readonly #fetch: FetchFunction;
  readonly #defaultHeaders: Headers;
  readonly #defaultHeaderPolicy: "same-origin" | "all";
  readonly #maxResponseBodyBytes: number | null;

  public constructor(options: FetchNetworkSessionOptions = {}) {
    this.#baseUrl = options.baseUrl === undefined ? undefined : new URL(options.baseUrl);
    this.#fetch = options.fetch ?? defaultFetch;
    this.#defaultHeaders = new Headers(options.defaultHeaders);
    this.#defaultHeaderPolicy = options.defaultHeaderPolicy ?? "same-origin";
    this.#maxResponseBodyBytes =
      options.maxResponseBodyBytes === undefined
        ? FetchNetworkSession.defaultMaxResponseBodyBytes
        : options.maxResponseBodyBytes;

    if (
      this.#defaultHeaderPolicy !== "same-origin" &&
      this.#defaultHeaderPolicy !== "all"
    ) {
      throw new TypeError("defaultHeaderPolicy must be 'same-origin' or 'all'");
    }
    if (
      this.#maxResponseBodyBytes !== null &&
      (!Number.isSafeInteger(this.#maxResponseBodyBytes) || this.#maxResponseBodyBytes < 0)
    ) {
      throw new RangeError("maxResponseBodyBytes must be a non-negative safe integer or null");
    }
    if (
      this.#defaultHeaderPolicy === "same-origin" &&
      (this.#baseUrl === undefined || this.#baseUrl.origin === "null") &&
      [...this.#defaultHeaders].length > 0
    ) {
      throw new TypeError(
        "defaultHeaders require a non-opaque baseUrl for same-origin scoping; use defaultHeaderPolicy 'all' only for trusted destinations",
      );
    }
  }

  public async data(input: NetworkInput, init?: RequestInit): Promise<NetworkDataResponse> {
    const request = this.#makeRequest(input, init);
    const response = await this.#perform(request);
    const body = await readBoundedBody(response, request, this.#maxResponseBodyBytes);
    throwIfRequestAborted(request);

    return new NetworkDataResponse({
      request,
      url: response.url || request.url,
      status: response.status,
      statusText: response.statusText,
      headers: response.headers,
      redirected: response.redirected,
      responseType: response.type,
      body,
    });
  }

  /**
   * Executes a request without buffering and returns the native `Response`.
   *
   * The caller owns streaming and body consumption. Browser CORS and CSP behavior is unchanged.
   */
  public async open(input: NetworkInput, init?: RequestInit): Promise<Response> {
    return this.#perform(this.#makeRequest(input, init));
  }

  #makeRequest(input: NetworkInput, init?: RequestInit): Request {
    const resolvedInput =
      typeof input === "string" && this.#baseUrl !== undefined
        ? new URL(input, this.#baseUrl)
        : input;
    // Only a default Content-Type is weighed against what the caller's `init` says, so a session
    // without one hands `init` to the constructor as it is.
    const observedInit =
      isObject(init) && this.#defaultHeaders.has("content-type")
        ? observeRequestInit(init)
        : undefined;
    const request = new Request(resolvedInput, observedInit?.view ?? init);
    if (
      [...this.#defaultHeaders].length === 0 ||
      (this.#defaultHeaderPolicy === "same-origin" &&
        (this.#baseUrl?.origin === "null" ||
          new URL(request.url).origin !== this.#baseUrl?.origin))
    ) {
      return request;
    }

    const headers = new Headers(this.#defaultHeaders);
    const keepsDefaultContentType =
      observedInit !== undefined && hasImplicitStringBodyType(input, observedInit.read);
    request.headers.forEach((value, name) => {
      if (name === "content-type" && keepsDefaultContentType && headers.has(name)) {
        return;
      }
      headers.set(name, value);
    });
    const redirect =
      this.#defaultHeaderPolicy === "same-origin" && request.redirect === "follow"
        ? "error"
        : request.redirect;
    return new Request(request, { headers, redirect });
  }

  async #perform(request: Request): Promise<Response> {
    throwIfRequestAborted(request);
    try {
      const response = await this.#fetch(request);
      if (request.signal.aborted) {
        cancelResponseBody(response, "cancelled");
        throwIfRequestAborted(request);
      }
      return response;
    } catch (error: unknown) {
      if (error instanceof NetworkError) {
        throw error;
      }
      if (request.signal.aborted || isAbortError(error)) {
        throw new NetworkError("cancelled", `Request cancelled for ${urlForErrorMessage(request.url)}`, {
          cause: error,
        });
      }
      throw new NetworkError("transport", `Transport failed for ${urlForErrorMessage(request.url)}`, {
        cause: error,
      });
    }
  }
}

const defaultFetch: FetchFunction = (input, init) => globalThis.fetch(input, init);

async function readBoundedBody(
  response: Response,
  request: Request,
  maxResponseBodyBytes: number | null,
): Promise<Uint8Array> {
  if (response.body === null) {
    return new Uint8Array();
  }
  if (request.method === "HEAD" || response.status === 204 || response.status === 205 || response.status === 304) {
    // Some browsers expose an empty stream for a response that cannot carry an HTTP body.
    cancelResponseBody(response, "bodyless-response");
    return new Uint8Array();
  }

  // Native Fetch exposes decoded bytes but can retain the compressed representation's headers.
  const encoding = response.headers.get("Content-Encoding")?.trim().toLowerCase();
  const declaredBytes = encoding === undefined || encoding === "identity"
    ? parseContentLength(response.headers.get("Content-Length"))
    : undefined;
  if (
    maxResponseBodyBytes !== null &&
    declaredBytes !== undefined &&
    declaredBytes > maxResponseBodyBytes
  ) {
    cancelResponseBody(response, "response-too-large");
    throw responseTooLarge(request, maxResponseBodyBytes, declaredBytes, 0);
  }

  const blocks: Uint8Array[] = [];
  let currentBlock: Uint8Array | undefined;
  let currentBlockOffset = 0;
  let receivedBytes = 0;
  let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;

  try {
    reader = response.body.getReader();
    while (true) {
      const result = await reader.read();
      if (result.done) {
        break;
      }
      const chunk = result.value;
      if (chunk.byteLength === 0) {
        continue;
      }
      receivedBytes += chunk.byteLength;
      if (maxResponseBodyBytes !== null && receivedBytes > maxResponseBodyBytes) {
        void reader.cancel("response-too-large").catch(() => {
          // Keep the deterministic size-policy failure when transport cleanup also fails.
        });
        throw responseTooLarge(
          request,
          maxResponseBodyBytes,
          declaredBytes,
          receivedBytes,
        );
      }
      let chunkOffset = 0;
      while (chunkOffset < chunk.byteLength) {
        if (currentBlock === undefined || currentBlockOffset === currentBlock.byteLength) {
          currentBlock = new Uint8Array(responseBlockSize(maxResponseBodyBytes));
          currentBlockOffset = 0;
          blocks.push(currentBlock);
        }
        const copyLength = Math.min(
          currentBlock.byteLength - currentBlockOffset,
          chunk.byteLength - chunkOffset,
        );
        currentBlock.set(chunk.subarray(chunkOffset, chunkOffset + copyLength), currentBlockOffset);
        currentBlockOffset += copyLength;
        chunkOffset += copyLength;
      }
    }
  } catch (error: unknown) {
    if (error instanceof NetworkError) {
      throw error;
    }
    if (request.signal.aborted || isAbortError(error)) {
      throw new NetworkError("cancelled", `Request cancelled for ${urlForErrorMessage(request.url)}`, {
        cause: error,
      });
    }
    throw new NetworkError("transport", `Response stream failed for ${urlForErrorMessage(request.url)}`, {
      cause: error,
    });
  } finally {
    reader?.releaseLock();
  }

  const body = new Uint8Array(receivedBytes);
  let offset = 0;
  let remainingBytes = receivedBytes;
  for (const block of blocks) {
    const copyLength = Math.min(block.byteLength, remainingBytes);
    body.set(block.subarray(0, copyLength), offset);
    offset += copyLength;
    remainingBytes -= copyLength;
  }
  return body;
}

function responseBlockSize(maxResponseBodyBytes: number | null): number {
  if (maxResponseBodyBytes === null) {
    return RESPONSE_BLOCK_BYTES;
  }
  return Math.max(1, Math.min(RESPONSE_BLOCK_BYTES, maxResponseBodyBytes));
}

function cancelResponseBody(response: Response, reason: string): void {
  void response.body?.cancel(reason).catch(() => {
    // The response is already being rejected; cleanup failure must not replace that result.
  });
}

function isObject(value: unknown): value is object {
  return (typeof value === "object" && value !== null) || typeof value === "function";
}

/** What the `Request` constructor read from a caller's `init` through its view. */
interface RequestInitRead {
  /** The caller's `body` as the constructor last read it, or `undefined` if it read none. */
  body: RequestInit["body"];
  /** A copy of the caller's `headers` as the constructor last read them, or `undefined` for none. */
  headers: Headers | undefined;
}

/**
 * Makes a view of a caller's `init` for the `Request` constructor, and records what the
 * constructor reads from it.
 *
 * The session has to know afterwards whether the caller sent a string body and named a
 * `Content-Type`. Reading `init` a second time for that is not an option: `init.headers` may be a
 * one-shot iterable, such as a generator, that the constructor exhausts, and any member may be a
 * getter that answers differently each time. So the constructor's own reads are the only ones.
 *
 * The view reads like `init`. Every member, one this module does not know included, comes from
 * `init` itself when the constructor asks for it, so a getter runs once, in the constructor's
 * order, and on `init` rather than on the view. The one difference is `headers`: the view answers
 * with a `Headers` copy, which the session can read again.
 */
function observeRequestInit(init: RequestInit): {
  readonly view: RequestInit;
  readonly read: RequestInitRead;
} {
  const read: RequestInitRead = { body: undefined, headers: undefined };
  let copiedHeaders: RequestInit["headers"];
  // The target is an empty object that inherits from `init`, not `init` itself: a proxy must
  // report the value its own target has for a frozen property, and the view reports a copy of
  // `init.headers`. The other two traps keep the view's own keys those of `init`, for a `Request`
  // implementation that copies its `init` instead of reading members from it.
  const view = new Proxy<RequestInit>(Object.create(init), {
    get(_target, member) {
      if (member === "body") {
        read.body = init.body;
        return read.body;
      }
      if (member === "headers") {
        const headers = init.headers;
        if (headers !== copiedHeaders) {
          copiedHeaders = headers;
          // Anything but an object is no `HeadersInit`; the constructor rejects it itself.
          read.headers = isObject(headers) ? new Headers(headers) : undefined;
        }
        return read.headers ?? headers;
      }
      return Reflect.get(init, member, init);
    },
    ownKeys: () => Reflect.ownKeys(init),
    getOwnPropertyDescriptor(_target, member) {
      const descriptor = Reflect.getOwnPropertyDescriptor(init, member);
      // A proxy may report a property that its target lacks only as configurable.
      return descriptor === undefined ? undefined : { ...descriptor, configurable: true };
    },
  });
  return { view, read };
}

/**
 * Whether the `Request` constructor gave a string `init.body` its implicit `text/plain` type
 * because the caller named no `Content-Type`.
 *
 * That type only says the body is a string, so a default `Content-Type` takes precedence over it.
 * A type the caller names, and the type a `FormData`, `URLSearchParams` or typed `Blob` body
 * carries, still override the default.
 */
function hasImplicitStringBodyType(input: NetworkInput, read: RequestInitRead): boolean {
  if (typeof read.body !== "string") {
    return false;
  }
  // The constructor reads headers from `init.headers` when present, otherwise from a `Request`
  // input, and adds the body's type only when neither names one.
  const callerHeaders = read.headers ?? (input instanceof Request ? input.headers : undefined);
  return callerHeaders?.has("content-type") !== true;
}

function parseContentLength(rawValue: string | null): number | undefined {
  if (rawValue === null || !/^\d+$/.test(rawValue)) {
    return undefined;
  }
  const parsed = Number(rawValue);
  return Number.isSafeInteger(parsed) ? parsed : undefined;
}

function responseTooLarge(
  request: Request,
  limitBytes: number,
  declaredBytes: number | undefined,
  receivedBytes: number,
): NetworkError {
  const sizeDetail =
    declaredBytes === undefined
      ? `${receivedBytes} bytes received`
      : `${declaredBytes} bytes declared`;
  return new NetworkError(
    "response-too-large",
    `Response from ${urlForErrorMessage(request.url)} exceeded ${limitBytes} bytes (${sizeDetail})`,
  );
}

const RESPONSE_BLOCK_BYTES = 64 * 1024;
