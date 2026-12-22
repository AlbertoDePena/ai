---
name: htmx-fastapi
description: Entry point for building or changing UI in this project's stack, which is FastAPI + Jinja2 templates + htmx 4 + Tailwind CSS, with Microsoft Entra ID (Azure app registration) login. Use this skill whenever the user works on hx-* attributes, FastAPI routes that return HTML, Jinja2 templates or partials, Tailwind styling, forms, validation errors, search, modals, login/session handling, or any interactive UI in the Python/FastAPI app, even if they don't mention htmx. It tells you which official skills to read first (FastAPI, htmx, frontend-design, web-design-guidelines) and holds only the project-specific rules those skills can't know.
---

# Project stack entry point

Stack: **FastAPI, Jinja2, htmx 4, Tailwind CSS, Entra ID login.** The server returns HTML; htmx adds interactivity; Tailwind is the only CSS system.

This skill is deliberately thin. General FastAPI, htmx and design guidance lives in the official skills below and changes with each release, so read them instead of relying on memory.

## 1. Read these first

| When the task involves | Read | Where to find it |
|---|---|---|
| Routes, dependencies, Pydantic models, FastAPI patterns | official **fastapi** skill | The `fastapi` skill. Fallback, if it isn't installed: the copy bundled in the installed package - `python -c "import fastapi, pathlib; print(pathlib.Path(fastapi.__file__).parent / '.agents/skills/fastapi/SKILL.md')"`. If that is missing too, the installed FastAPI predates it; say so and continue. |
| `hx-*` attributes, swaps, events, headers, extensions | **htmx** skill -> `htmx-guidance.md` | Vendored verbatim from `bigskysoftware/htmx` `dist/skills` at a pinned release; `.version` in that skill says which. Fallback: https://four.htmx.org/llms.txt |
| A request that misbehaves | **htmx** skill -> `htmx-debugging.md` | same source |
| Moving htmx 2 templates to 4 | **htmx** skill -> `htmx-upgrade-from-htmx2.md`, then `npx htmx.org@4 upgrade-check -- ./app/templates` | same source |
| New or restyled pages and components | **frontend-design** and **web-design-guidelines** | skills of those names, if installed |

Those htmx files are htmx's own, so they track the library rather than this
project: check `.version` before trusting a detail that changed between 4.0.x
releases.

Read the relevant ones before writing code. If one isn't available, say so in one line and continue with the project rules below.

## 2. Precedence when guidance conflicts

1. The user's explicit request.
2. **This skill's project rules** (section 3).
3. Official FastAPI and htmx skills, for how those tools work.
4. frontend-design and web-design-guidelines, for look, layout and accessibility only. Ignore any React/JSX, component-library or client-state advice from them.

htmx 4 is the target. Check the project's `<script>` tag: if it loads htmx 2.x, say so and follow htmx 2 conventions instead (inheritance is implicit there, 4xx/5xx don't swap, `hx-disabled-elt` replaces `hx-disable`).

## 3. Project rules

### Tailwind CSS (required)

- **Tailwind is the only styling system.** No inline `style=""`, no per-page CSS files, no Bootstrap or other frameworks. A small CSS entry file for Tailwind itself, `@layer` additions and design tokens is fine.
- **Check the Tailwind version first.** v3 scans via `content` in `tailwind.config.js`; v4 uses `@source` and `@theme` in CSS. Make sure `templates/` including `partials/` is scanned. Don't ship the Play CDN script to production.
- **Complete class strings only.** Never build names dynamically (`"bg-" + color`). Use full strings or a lookup dict of full class names.
- **Design skills output becomes Tailwind.** frontend-design's palette and type plan must be expressed as theme tokens (v3 `theme.extend`, v4 `@theme`) and used via utilities, not hard-coded hex values scattered in markup. If the project already defines tokens, reuse them before inventing new ones. Treat "Tailwind only" as part of the design brief.
- **Fragments must style themselves.** A partial must look right on its own; don't rely on a parent selector that exists only in the full page.
- **Request state:** htmx adds `htmx-request` to the requesting element (or the `hx-indicator` target) and `htmx-indicator` marks indicator elements. Style them with Tailwind variants such as `group-[.htmx-request]:inline`. Set `includeIndicatorCSS` to `false` if Tailwind handles all indicator styling.
- Repeated markup goes into Jinja macros or partials, not `@apply` piles.

### Structure

```
app/templates/
  base.html       # layout; loads htmx 4 pinned to an exact version; <div id="toasts">
  pages/          # full pages (extend base.html)
  partials/       # fragments, named _thing.html (never extend base.html)
```

- Pin htmx to an exact 4.x version. npm's `latest` stays on 2.x until early 2027, so an unpinned install gets htmx 2.
- Same route, two responses: partial for htmx requests, full page otherwise (direct visit, refresh, back button, no-JS). Use one helper and add `Vary: HX-Request`.

```python
def is_htmx(request: Request) -> bool:
    return request.headers.get("HX-Request") == "true"

def render(request: Request, page: str, partial: str, ctx: dict):
    resp = templates.TemplateResponse(request, partial if is_htmx(request) else page, ctx)
    resp.headers["Vary"] = "HX-Request"
    return resp
```

- UI endpoints return HTML, never JSON. API clients get separate `/api/...` routes.
- Every swap target has a stable `id` and is targeted explicitly. Reset forms by swapping in a fresh form from the server (`outerHTML`); morphing preserves input values and can't reset a form.

### Responses and errors

- htmx 4 swaps every status except 204 and 304. Return validation failures as **422 with the re-rendered form** targeted at the form itself. Keep **5xx** from replacing the UI: `<meta name="htmx-config" content='{"noSwap": [204, 304, "5xx"]}'>` or `hx-status:5xx="swap:none"`. Show failures via a toast from the `htmx:response:error` / `htmx:error` events.
- Redirects for htmx requests use `HX-Redirect` or `HX-Location`, not a 302.
- `hx-delete` sends no form fields, so put the row id in the URL. Delete returns `200` with an empty body (a 204 would leave the element in place).

### Authentication: Entra ID

- Server-side authorization code flow (`msal` or `authlib`), confidential client, **server-side session cookie** (`HttpOnly`, `Secure`, `SameSite=Lax`). Tokens never reach the browser, templates or `localStorage`. Secrets come from environment variables or a secret store.
- Authorization is a FastAPI dependency (`require_user`, `require_role("...")`) mapped from Entra app roles or groups. Hiding a button is not access control.
- **Expired session during an htmx request:** don't redirect to the Entra login page (the fetch follows it cross-origin and fails). Return **204 with `HX-Redirect: /login`**; a 204 never swaps. Non-htmx requests get a normal 303. Test this path after any htmx upgrade; it is a judgment call, not documented behavior.
- Preserve a validated same-site `next` path; never redirect to an arbitrary URL from user input.

### CSRF and security

- A session cookie means CSRF protection is required. Send the token on every non-GET request with an **inherited** header, otherwise it never reaches child elements: `<body hx-headers:inherited='{"X-CSRF-Token": "{{ csrf_token }}"}'>`. Verify it in a dependency.
- Jinja2 autoescape stays on; never `|safe` user input. Use the `hx-csp` extension if CSP forbids inline scripts.

### UX

- `hx-indicator` for requests over ~200 ms; `hx-disable="this"` on submit buttons (htmx 4 meaning; in htmx 2 it's `hx-disabled-elt`).
- `hx-boost:inherited="true"` on `<body>` or nav, keeping real `href`s.
- Default timeout is 60 s; long reports go to a background job with a polling or streaming fragment.
- Keep native `<button>`/`<a>` semantics, manage focus after swaps that remove the focused element, and use `aria-live` for toasts.

## 4. Known discrepancies (verify, don't guess)

- ~~**Selectors with spaces in `hx-trigger`.**~~ **Resolved** against
  `htmx-guidance.md` (htmx 4.0.2), which states it directly: a `from` or
  `target` selector containing whitespace or commas needs single quotes, double
  quotes, or the `<.../>` wrapper - `from:'form input'`, `from:"form input"`, or
  `from:<form input/>`. The htmx 2 parentheses form was from a stale
  third-party copy of the skill; the `htmx` skill is now vendored from
  `bigskysoftware/htmx` itself, so prefer it over any other copy.
- **Inline handlers:** `hx-on:htmx:after:swap="..."` - confirmed against
  `htmx-guidance.md` (4.0.2), "Inline Event Handlers". Not the htmx 2
  `hx-on::after-swap`.
- The 204 + `HX-Redirect` session-expiry handling above is untested against htmx 4.

## Self-check

- [ ] Did I read the relevant official skills first (or say they were missing)?
- [ ] Is htmx pinned to an exact 4.x version, and did I check the project isn't on 2.x?
- [ ] Are inherited attributes written with `:inherited`, including the CSRF header?
- [ ] Do 422s render inline, and are 5xx kept from swapping over the UI?
- [ ] Does every pushed URL work on a hard refresh and back button?
- [ ] Is all styling Tailwind utilities, with complete class strings and `partials/` scanned?
- [ ] Do protected routes use an auth dependency, and does session expiry redirect correctly for htmx requests?
