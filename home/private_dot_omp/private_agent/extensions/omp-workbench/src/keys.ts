/**
 * Raw terminal input matching for row views.
 *
 * The reactive pi-tui hands a `ctx.ui.custom` rows object the raw bytes of
 * each key it receives (`handleInput(data)`); its old `Key` / `matchesKey`
 * helpers are gone. The keys these surfaces bind are matched here directly.
 */

/** A key the surfaces bind, e.g. `"escape"`, `"ctrl+r"`, `"alt+w"`. */
export type KeySpec =
	| "escape"
	| "enter"
	| "tab"
	| "shift+tab"
	| "backspace"
	| "up"
	| "down"
	| "left"
	| "right"
	| "pageUp"
	| "pageDown"
	| "home"
	| "end"
	| "delete"
	| `ctrl+${string}`
	| `alt+${string}`;

/** Raw sequences a named key may arrive as (CSI and SS3 forms). */
const NAMED: Readonly<Record<string, readonly string[]>> = {
	enter: ["\r", "\n"],
	tab: ["\t"],
	"shift+tab": ["\x1b[Z"],
	backspace: ["\x7f", "\b"],
	up: ["\x1b[A", "\x1bOA"],
	down: ["\x1b[B", "\x1bOB"],
	right: ["\x1b[C", "\x1bOC"],
	left: ["\x1b[D", "\x1bOD"],
	pageUp: ["\x1b[5~"],
	pageDown: ["\x1b[6~"],
	home: ["\x1b[H", "\x1b[1~", "\x1bOH"],
	end: ["\x1b[F", "\x1b[4~", "\x1bOF"],
	delete: ["\x1b[3~"],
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
	if (spec.startsWith("alt+")) {
		const name = spec.slice("alt+".length);
		return name.length === 1 && data === `\x1b${name}`;
	}
	return false;
}
