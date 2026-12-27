import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import * as esbuild from "esbuild";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const distDir = path.resolve(__dirname, "..", "dist");
const outFile = path.join(distDir, "studio.html");
const cssPath = path.join(__dirname, "src", "studio.css");
const entryPath = path.join(__dirname, "src", "studio.ts");

function escapeInlineScript(js) {
  return js.replace(/<\/script/gi, "<\\/script");
}

function escapeInlineStyle(css) {
  return css.replace(/<\/style/gi, "<\\/style");
}

/**
 * `@modelcontextprotocol/ext-apps` imports `zod/v4`, whose barrel files pull in
 * 40+ locale bundles (~265 KiB), AOT `compile.js` (~30 KiB), and JSON Schema
 * converters (~33 KiB) that this browser UI never calls. Replace only those
 * unused modules while keeping full Zod runtime validation & MCP App SDK intact.
 */
const zodSlimPlugin = {
  name: "zod-slim",
  setup(b) {
    b.onLoad({ filter: /zod[/\\]v4[/\\]locales[/\\]index\.js$/ }, () => ({
      contents: 'export { default as en } from "./en.js";',
      loader: "js",
    }));
    b.onLoad({ filter: /zod[/\\]v4[/\\]core[/\\]compile\.js$/ }, () => ({
      contents: [
        'export const INVALID = Symbol.for("zod.compile.invalid");',
        "export class ZodCompileAsyncError extends Error {}",
        "export class ZodCompileUnsupportedError extends Error {}",
        'export function compile() { throw new Error("zod compile omitted from studio bundle"); }',
        'export function withParser() { throw new Error("zod withParser omitted from studio bundle"); }',
        'export function compileFn() { throw new Error("zod compileFn omitted from studio bundle"); }',
      ].join("\n"),
      loader: "js",
    }));
    b.onLoad({ filter: /zod[/\\]v4[/\\]classic[/\\]from-json-schema\.js$/ }, () => ({
      contents: 'export function fromJSONSchema() { throw new Error("zod fromJSONSchema omitted from studio bundle"); }',
      loader: "js",
    }));
    b.onLoad({ filter: /zod[/\\]v4[/\\]core[/\\]json-schema-processors\.js$/ }, () => ({
      contents: [
        "export const allProcessors = {};",
        'export function toJSONSchema() { throw new Error("zod toJSONSchema omitted from studio bundle"); }',
      ].join("\n"),
      loader: "js",
    }));
    b.onLoad({ filter: /zod[/\\]v4[/\\]core[/\\]json-schema-generator\.js$/ }, () => ({
      contents: 'export class JSONSchemaGenerator { constructor() { throw new Error("zod JSONSchemaGenerator omitted from studio bundle"); } }',
      loader: "js",
    }));
    b.onLoad({ filter: /zod[/\\]v4[/\\]core[/\\]to-json-schema\.js$/ }, () => ({
      contents: "",
      loader: "js",
    }));
  },
};

async function build() {
  const [jsResult, cssResult] = await Promise.all([
    esbuild.build({
      entryPoints: [entryPath],
      bundle: true,
      format: "iife",
      platform: "browser",
      target: ["es2022"],
      minify: true,
      write: false,
      legalComments: "none",
      plugins: [zodSlimPlugin],
      define: {
        "process.env.NODE_ENV": "\"production\"",
      },
    }),
    esbuild.build({
      entryPoints: [cssPath],
      bundle: true,
      minify: true,
      write: false,
      legalComments: "none",
    }),
  ]);

  const jsCode = jsResult.outputFiles[0].text;
  const cssCode = cssResult.outputFiles[0].text;

  const html = [
    "<!doctype html>",
    "<html lang=\"en\">",
    "<head>",
    "<meta charset=\"utf-8\">",
    "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1\">",
    "<title>MetaFS Studio</title>",
    `<style>${escapeInlineStyle(cssCode)}</style>`,
    "</head>",
    "<body>",
    "<div id=\"app\"></div>",
    `<script>${escapeInlineScript(jsCode)}</script>`,
    "</body>",
    "</html>",
    "",
  ].join("\n");

  fs.mkdirSync(distDir, { recursive: true });
  fs.writeFileSync(outFile, html, "utf8");

  const bytes = Buffer.byteLength(html, "utf8");
  const kib = (bytes / 1024).toFixed(1);
  console.log(`Built ${path.relative(path.resolve(__dirname, "..", "..", ".."), outFile)}: ${bytes} bytes (${kib} KiB)`);

  if (bytes >= 250 * 1024) {
    throw new Error(`Bundle exceeds 250 KiB limit: ${bytes} bytes`);
  }
  const extMatch = html.match(/<(script|link)[^>]+https?:\/\//i);
  if (extMatch) {
    throw new Error(`External resource reference detected: ${extMatch[0]}`);
  }
}

build().catch((err) => {
  console.error(err);
  process.exit(1);
});
