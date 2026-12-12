import { BridgeError } from "../protocol/errors";

export function throwIfAborted(signal?: AbortSignal): void {
  if (signal?.aborted) {
    throw new BridgeError("aborted", "请求已取消", { retryable: false, cause: signal.reason });
  }
}

export function abortableDelay(milliseconds: number, signal?: AbortSignal): Promise<void> {
  throwIfAborted(signal);
  return new Promise((resolve, reject) => {
    const cleanup = () => signal?.removeEventListener("abort", onAbort);
    const finish = () => {
      cleanup();
      resolve();
    };
    const onAbort = () => {
      clearTimeout(timeout);
      cleanup();
      reject(new BridgeError("aborted", "请求已取消", { retryable: false, cause: signal?.reason }));
    };
    const timeout = setTimeout(finish, milliseconds);
    signal?.addEventListener("abort", onAbort, { once: true });
    if (signal?.aborted) onAbort();
  });
}

export async function withAbort<T>(promise: Promise<T>, signal?: AbortSignal): Promise<T> {
  if (!signal) return promise;
  throwIfAborted(signal);
  return new Promise<T>((resolve, reject) => {
    const onAbort = () => {
      signal.removeEventListener("abort", onAbort);
      reject(new BridgeError("aborted", "请求已取消", { retryable: false, cause: signal.reason }));
    };
    signal.addEventListener("abort", onAbort, { once: true });
    promise.then(resolve, reject).finally(() => {
      signal.removeEventListener("abort", onAbort);
    });
  });
}
