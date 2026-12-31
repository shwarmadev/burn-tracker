/// <reference types="vitest/config" />
import { defineConfig, type Plugin } from "vite";
import react from "@vitejs/plugin-react";
import { fileURLToPath } from "node:url";

const here = (p: string) => fileURLToPath(new URL(p, import.meta.url));

/** Inlines the built script and styles into index.html, so the app loads one string with no file or network reads. */
function inline(): Plugin {
  return {
    name: "burn-inline",
    enforce: "post",
    generateBundle(_, bundle) {
      const page = bundle["index.html"];
      if (!page || page.type !== "asset") return;
      let html = String(page.source);
      for (const [name, f] of Object.entries(bundle)) {
        const at = (attr: string) => new RegExp(`<[^>]*${attr}="\\./${name.replace(/[.]/g, "\\.")}"[^>]*>(</script>)?`);
        if (f.type === "chunk") html = html.replace(at("src"), () => `<script type="module">${f.code.replace(/<\/script/gi, "<\\/script")}</script>`);
        else if (name.endsWith(".css")) html = html.replace(at("href"), () => `<style>${String(f.source)}</style>`);
        else continue;
        delete bundle[name];
      }
      page.source = html;
    },
  };
}

export default defineConfig({
  root: here("./app"),
  base: "./",
  plugins: [react(), inline()],
  build: {
    outDir: here("./dist"),
    emptyOutDir: true,
    assetsInlineLimit: Number.MAX_SAFE_INTEGER,
    cssCodeSplit: false,
    modulePreload: false,
    rollupOptions: { output: { inlineDynamicImports: true } },
  },
  test: {
    root: here("."),
    environment: "jsdom",
  },
});
