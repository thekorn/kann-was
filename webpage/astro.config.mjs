import { defineConfig } from "astro/config";

// A static site: `pnpm build` writes plain HTML, CSS and fonts to dist/.
export default defineConfig({
  output: "static",
});
