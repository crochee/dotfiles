**Load this reference when:** implementing a component, fixing an accessibility finding, choosing ARIA, managing focus in a SPA, building forms or dialogs, or setting the automated accessibility gate.

## The rule that prevents most findings

**Use the native element.** A `button` is keyboard-operable, focusable, announced with a role, activated by Enter and Space, and disabled by `disabled` — all of which a `div` must reimplement, usually incompletely.

| Need | Element | Not |
|---|---|---|
| Action | `<button type="button">` | `<div onClick>` / `<a href="#">` |
| Navigation | `<a href>` | `<button onClick={() => navigate()}>` |
| Text input | `<input>` with `<label>` | `<input placeholder="Email">` |
| Group of controls | `<fieldset><legend>` | a `<div>` with a heading nearby |
| Dialog | `<dialog>` + `showModal()` | a fixed-position `<div>` |
| Toggle | `<input type="checkbox">` (or `role="switch"` with full keyboard support) | a styled `<div>` with `aria-checked` |
| Disclosure | `<details><summary>` | a custom button without `aria-expanded` |
| Progress | `<progress>` | an animated div |

**First rule of ARIA: don't use ARIA if a native element does the job.** The second: a role does not add behaviour. `role="button"` without `tabindex="0"`, key handling, and a click handler is a lie to assistive technology; `aria-checked` without state change is worse than no ARIA.

## Semantics and structure

- **One `h1` per page**, headings in order; a heading level chosen for its size is a styling bug, not a document structure.
- **Landmarks**: `header`, `nav`, `main`, `footer`, and `main` exactly once. A SPA route change must update `document.title` and move focus to `main` (or an `h1`), or screen-reader users never learn the page changed.
- **Lists are lists** (`ul`/`ol`); a table of data is a `<table>` with `<th scope>`; a layout grid is not a table.
- **Links and buttons read differently**: a link navigates, a button acts. A control that navigates but is a button loses middle-click, copy-link and the context menu.

## Name, role, value

Every control needs an accessible name that **contains its visible text** (WCAG 2.5.3, label in name): a "Search" button labelled `aria-label="submit"` breaks voice control.

- `<label for>` for form controls; `aria-label` only when no visible text exists; `aria-labelledby` to reuse visible text.
- An icon-only button needs an accessible name and a visible tooltip; an icon plus text needs nothing.
- Decorative images get `alt=""`; informative images describe the information, not the picture ("Revenue by quarter, Q1 12k rising to Q4 48k", not "chart").
- State is exposed, not implied: `aria-expanded`, `aria-pressed`, `aria-selected`, `aria-current`, `disabled` — matching what the CSS shows.

## Focus

Focus is the keyboard user's cursor, and in a SPA it is the thing most easily lost.

- **Visible focus always.** `:focus-visible` with a ring that meets 3:1 against both the control and the background; never `outline: none` without a replacement. WCAG 2.2 adds *focus not obscured* (2.4.11) — a sticky header must not cover the focused control.
- **Logical order** follows the DOM; `tabindex` above 0 is a smell that reorders without fixing the structure.
- **Skip link** as the first focusable element, targeting `main`.
- **Dialogs**: move focus in, trap it, `Esc` closes, and focus returns to the trigger. The native `<dialog>` with `showModal()` gives the trap and the inert background for free.
- **Route change**: focus the new `h1`/`main` and announce the title; do not leave focus on a link that no longer exists.
- **Removing a row** from a list: move focus to the next row or the list container, never to `<body>`.
- **Do not auto-focus** on load unless the user's job starts there; a surprise focus jump breaks screen-reader reading order.

## Live regions

Async results need an announcement, or a screen-reader user never learns the save succeeded.

- **`role="status"` / `aria-live="polite"`** for success and non-urgent updates; `role="alert"` / `assertive` only for errors that need immediate attention.
- **The region must exist before the text arrives** — mount an empty live region, then fill it; inserting the region and its text together announces nothing in most implementations.
- **Do not announce everything.** A live region on a list that re-renders on every keystroke is noise; announce the result, not progress ticks.
- **Toasts**: a toast outside a live region is invisible to assistive technology; pair `role="status"` with a persistent (dismissible, non-timeout) alternative for errors.

## Forms

- **Label above the field**, associated with `for`/`id`; placeholder is a hint, never the label.
- **Required** marked visibly and with `required`/`aria-required`; explain the format before the error, not after.
- **Errors at the field**: `aria-invalid="true"`, `aria-describedby` pointing at the message, and the message text stating what to do.
- **Error summary** at the top of a long form, with links to the fields, on submit failure — a screen-reader user should not have to traverse the whole form to discover what failed.
- **Never colour-only**: error state needs text or an icon plus text (WCAG 1.4.1).
- **Do not disable the submit button** as the only validation; it hides why. Validate on submit, keep focus in the form, surface the reason.
- **Preserve input on error** — a cleared form is a second failure.

## Contrast, targets, and the WCAG 2.2 additions

| Requirement | Value |
|---|---|
| Body text | 4.5:1 |
| Large text (≥24px, or ≥18.66px bold) | 3:1 |
| UI component boundaries, icons, focus indicators | 3:1 |
| Target size (2.5.8) | ≥24×24 CSS px (44×44 for primary mobile) |
| Focus appearance (2.4.13) | visible area and contrast, not just "a focus style exists" |
| Dragging (2.5.7) | a non-drag alternative for every drag interaction |
| Consistent help (3.2.6) | help in the same place on every page that has it |

Contrast is computed from the **rendered** colours, including overlays, gradients and disabled states (disabled controls are exempt from 1.4.3 but not from usability).

## Motion, zoom and reflow

- **`prefers-reduced-motion: reduce`** removes the parallax, the load sequence and non-essential transitions; content must still appear.
- **No auto-playing motion over 5 s** without pause/stop (2.2.2); no flashing above 3 Hz.
- **200% zoom and 320 CSS px width** must not require horizontal scrolling for content (reflow), and text must survive 1.5× line-height and letter-spacing without clipping.
- **Text in images** is invisible to translation and zoom; use text.

## Testing

- **axe** catches roughly a third of real issues: missing names, bad roles, contrast on flat backgrounds, duplicate ids. It does not test focus order, keyboard traps, announcements, or whether the label makes sense.
- **Keyboard walk**: unplug the mouse, complete the primary journey. Every control reachable, focus visible, no trap except in an open dialog, focus returns after closing.
- **Screen-reader smoke**: one pass with VoiceOver (macOS/Safari) or NVDA (Windows/Firefox) per release on the main journey — the announcement quality is not machine-checkable.
- **Baseline ratchet in CI** per [testing.md](testing.md#accessibility-tests): new violations fail, old ones burn down on a schedule.

## Component checklist

| Component | Non-negotiables |
|---|---|
| Dialog | `showModal()`, labelled by its heading, focus trapped and returned, `Esc` closes |
| Menu / dropdown | `aria-haspopup`/`aria-expanded`, arrow-key navigation, `Esc`, focus returns |
| Tabs | `role="tablist"`, roving `tabindex`, arrow keys move selection, panel labelled |
| Combobox | `aria-expanded`, `aria-controls`, `aria-activedescendant`, typed filtering announced |
| Toast | live region for success, persistent/dismissible for errors |
| Table | `<th scope>`, caption, sort state exposed via `aria-sort` |
| Accordion | native `<details>` or button + `aria-expanded` + `aria-controls` |

## Sources

| Tag | Source |
|---|---|
| `[WCAG]` | WCAG 2.2 — https://www.w3.org/TR/WCAG22/ |
| `[WAI]` | WAI-ARIA Authoring Practices (patterns) — https://www.w3.org/WAI/ARIA/apg/ |
| `[MDN]` | MDN: `<dialog>`, ARIA, focus management — https://developer.mozilla.org/ |
| `[AXE]` | axe-core rules — https://github.com/dequelabs/axe-core |
