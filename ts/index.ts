import { createRequire } from "node:module";
import path, { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

export type SubscribeCallback = (error: Error | null) => void;

export interface SubscribeOptions {
  forcePolling?: boolean;
  pollingIntervalMs?: number;
  waitTimeoutMs?: number;
}

export interface Subscription {
  unsubscribe(): Promise<void>;
}

interface NativeSubscription {
  unsubscribe(): void;
}

interface NativeAddon {
  subscribe(root: string, callback: SubscribeCallback, options?: SubscribeOptions): NativeSubscription;
}

const require = createRequire(import.meta.url);
const binding = nativeAddon();

export const { subscribe } = createWrapper(binding);

function createWrapper(native: NativeAddon) {
  return {
    async subscribe(
      root: string,
      callback: SubscribeCallback,
      options: SubscribeOptions = {},
    ): Promise<Subscription> {
      if (typeof callback !== "function") {
        throw new TypeError("subscribe callback must be a function");
      }

      const resolvedRoot = path.resolve(root);
      const normalizedOptions = normalizeOptions(options);
      const nativeSubscription = native.subscribe(resolvedRoot, callback, normalizedOptions);

      return {
        async unsubscribe() {
          nativeSubscription.unsubscribe();
        },
      };
    },
  };
}

function normalizeOptions(options: SubscribeOptions): SubscribeOptions {
  return {
    forcePolling: options.forcePolling ?? false,
    pollingIntervalMs: options.pollingIntervalMs ?? 500,
    waitTimeoutMs: options.waitTimeoutMs ?? 250,
  };
}

function nativeAddon(): NativeAddon {
  return require(defaultAddonPath()) as NativeAddon;
}

function defaultAddonPath(): string {
  const here = dirname(fileURLToPath(import.meta.url));
  return resolve(here, "..", "zig-out", "lib", "colchis.node");
}
