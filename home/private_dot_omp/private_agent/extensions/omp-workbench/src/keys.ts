/**
 * Raw terminal input matching for row views.
 *
 * The reactive pi-tui hands a `ctx.ui.custom` rows object the raw bytes of
 * each key it receives (`handleInput(data)`) and ships no key matcher, so the
 * keys the workbench binds are matched here.
 */

/** A key the workbench binds, e.g. `"escape"`, `"ctrl+r"`, `"pageUp"`. */
export type KeySpec =
	| "escape"
	| "enter"
	| "tab"
	| "backspace"
	| "up"
	| "down"
	| "pageUp"
	| "pageDown"
	| `ctrl+${string}`;

/** Raw sequences a named key may arrive as (CSI and SS3 forms). */
const NAMED: Readonly<Record<string, readonly string[]>> = {
	enter: ["\r", "\n"],
	tab: ["\t"],
	backspace: ["\x7f", "\b"],
	up: ["\x1b[A", "\x1bOA"],
	down: ["\x1b[B", "\x1bOB"],
	pageUp: ["\x1b[5~"],
	pageDown: ["\x1b[6~"],
};

/** True when `data` is one terminal input sequence for `spec`. */
export function matchesKey(data: string, spec: KeySpec): boolean {
	if (spec === "escape") return data === "\x1b";
	const named = NAMED[spec];
	if (named) return named.includes(data);
	if (spec.startsWith("ctrl+")) {
		const name = spec.slice("ctrl+".length);
		if (name.length !== 1) return false;
		const letter = name.toLowerCase();
		const code = letter.charCodeAt(0);
		if (code < 0x61 || code > 0x7a) return false;
		return data === String.fromCharCode(code - 0x60);
	}
	return false;
}
