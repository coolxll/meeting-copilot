import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { afterEach, describe, expect, it } from "vitest";
import { BridgePanel, getRuntimeExtensionId } from "../src/ui/BridgePanel";

const originalChromeDescriptor = Object.getOwnPropertyDescriptor(globalThis, "chrome");

function setMockChrome(value: unknown): void {
  Object.defineProperty(globalThis, "chrome", {
    value,
    configurable: true,
    writable: true,
  });
}

function restoreChrome(): void {
  if (originalChromeDescriptor) {
    Object.defineProperty(globalThis, "chrome", originalChromeDescriptor);
  } else {
    Reflect.deleteProperty(globalThis, "chrome");
  }
}

describe("BridgePanel Paired Extension ID UX", () => {
  afterEach(() => {
    restoreChrome();
  });

  it("renders chrome.runtime.id with Copy button and Settings hint in both popup and options", () => {
    const extId = "abcdefghijklmnopabcdefghijklmnop";
    setMockChrome({ runtime: { id: extId } });

    expect(getRuntimeExtensionId()).toBe(extId);

    for (const mode of ["popup", "options"] as const) {
      const html = renderToStaticMarkup(createElement(BridgePanel, { mode }));
      expect(html).toContain(extId);
      expect(html).toContain("复制扩展 ID");
      expect(html).toContain("已配对扩展 ID");
      expect(html).toContain("MeetingCopilot.app");
      expect(html).toContain("云上实时转写（千问听悟）");
      expect(html).toContain("千问录音(听悟)");
      expect(html).toContain("打开千问空间登录");
      expect(html).toContain("检测状态");
      expect(html).not.toMatch(/disabled=""[^>]*>复制扩展 ID/);
    }
  });

  it("safely degrades when chrome or chrome.runtime.id is undefined in test environments", () => {
    Reflect.deleteProperty(globalThis, "chrome");
    expect(getRuntimeExtensionId()).toBe("");
    const noChromeHtml = renderToStaticMarkup(createElement(BridgePanel, { mode: "popup" }));
    expect(noChromeHtml).toContain("复制扩展 ID");
    expect(noChromeHtml).toContain("已配对扩展 ID");
    expect(noChromeHtml).toMatch(/disabled=""[^>]*>复制扩展 ID/);

    setMockChrome({ runtime: {} });
    expect(getRuntimeExtensionId()).toBe("");
    const noIdHtml = renderToStaticMarkup(createElement(BridgePanel, { mode: "options" }));
    expect(noIdHtml).toContain("复制扩展 ID");
    expect(noIdHtml).toMatch(/disabled=""[^>]*>复制扩展 ID/);
  });
});
