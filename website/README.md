# Shader Protocol website

Static site for Shader Protocol. GitHub Actions publishes this folder to GitHub Pages on every push to `main` (see `.github/workflows/pages.yml`). You can also run that workflow by hand with **Actions → Deploy website to GitHub Pages → Run workflow**.

The repository is still [github.com/Chenz0-13/shade-protocol](https://github.com/Chenz0-13/shade-protocol). A later rename will redirect. Until then the project site is `https://chenz0-13.github.io/shade-protocol/`. Page links are relative so they work at that path.

The testnet app source is `app/`. The Pages workflow builds it into `website/app/` before upload, including the development circuit files used for in-browser proofs. Those files are a single-party development setup.

`shader-agent-widget.js` is the Shader Agent drawer for the marketing page and `/app/`. It defaults to on. Add `?agent=off` to hide it. If `VITE_SHADER_AGENT_PROXY_URL` is unset, the widget answers from a local guide and the live pool snapshot. Deploy notes for the AI proxy are in `workers/shader-agent/README.md`.

## Custom domain

1. Rename `CNAME.example` to `CNAME`. The file should contain only the real domain, one line, with no scheme or path. The placeholder is `shaderprotocol.xyz`; change that line if the domain is different, then commit and push to `main`.
2. In the repository, open **Settings → Pages** and set **Source** to **GitHub Actions**.
3. At the DNS host for the domain, add these records (GitHub Pages anycast addresses):

   Apex (`shaderprotocol.xyz`, or your domain):

   | Type | Name | Value |
   | --- | --- | --- |
   | A | `@` | `185.199.108.153` |
   | A | `@` | `185.199.109.153` |
   | A | `@` | `185.199.110.153` |
   | A | `@` | `185.199.111.153` |
   | AAAA | `@` | `2606:50c0:8000::153` |
   | AAAA | `@` | `2606:50c0:8001::153` |
   | AAAA | `@` | `2606:50c0:8002::153` |
   | AAAA | `@` | `2606:50c0:8003::153` |

   `www`:

   | Type | Name | Value |
   | --- | --- | --- |
   | CNAME | `www` | `chenz0-13.github.io` |

   Remove any conflicting A, AAAA, or CNAME records on those names (including a parking-page record).

4. After the Pages deployment is green and DNS has propagated, return to **Settings → Pages** and enable **Enforce HTTPS**. Certificate issuance can take a while after the domain first resolves to GitHub.

Until `CNAME` exists, the site is served at `https://chenz0-13.github.io/shade-protocol/`.
