import { defineConfig } from "cf/config";

// `just deploy-webpage` builds the site and uploads dist/ with `cf deploy dist`
// to this Cloudflare Worker, which only serves the static files. A redirect
// rule in the kann-was.design zone sends the bare domain to www.
export default defineConfig({
  accountId: "e51a52022ceb2c932a3393880f0352eb",
  worker: {
    name: "kann-was-website",
    compatibilityDate: "2026-12-01",
    assets: {
      htmlHandling: "auto-trailing-slash",
      notFoundHandling: "404-page",
    },
    domains: ["www.kann-was.design", "kann-was.design"],
    workersDev: false,
    previewUrls: false,
  },
});
