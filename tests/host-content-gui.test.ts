import { afterEach, describe, expect, test } from "bun:test";
import { type HostKind, removeHostRoots, withHost } from "./helpers/host";

afterEach(removeHostRoots);

// Files every host deploys, so the GUI layer shows in their content.
const OPTIONS = ".config/nvim/lua/configs/options.lua";
const BOOTSTRAP = ".config/nvim/lua/configs/init.lua";
const MISE = ".config/mise/config.toml";

/** A piece of one of them: the lines a host with its layer gets, and a word any trace of it carries. */
interface Piece {
	name: string;
	lines: string[];
	trace: string;
}

// Every host yanks to the clipboard; headless hosts fall back to OSC 52.
const CLIPBOARD: Piece = {
	name: "clipboard",
	lines: ['vim.o.clipboard = "unnamedplus"'],
	trace: 'vim.o.clipboard = "unnamedplus"',
};
const OSC52: Piece = {
	name: "osc52",
	lines: ['vim.g.clipboard = "osc52"'],
	trace: 'vim.g.clipboard = "osc52"',
};
// Colima runs dockerd inside a Lima VM: the two are pinned together.
const MAC_TOOLS: Piece = {
	name: "mac tools",
	lines: ['"aqua:lima-vm/lima" = "latest"', '"aqua:abiosoft/colima" = "latest"'],
	trace: "colima",
};

// One row per host: whether it has the GUI layer and the mac layer.
const HOSTS: { kind: HostKind; gui: boolean; mac: boolean }[] = [
	{ kind: "headless", gui: false, mac: false },
	{ kind: "wsl", gui: true, mac: false },
	{ kind: "linux", gui: true, mac: false },
	{ kind: "mac", gui: true, mac: true },
];

const TIMEOUT = 120_000;

// gopass is the password-store CLI, for every host; its browser bridge serves nobody.
const GOPASS: Piece = {
	name: "gopass",
	lines: ['"aqua:gopasspw/gopass" = "latest"'],
	trace: '"aqua:gopasspw/gopass"',
};
const GOPASS_JSONAPI: Piece = {
	name: "gopass-jsonapi",
	lines: ['"github:gopasspw/gopass-jsonapi" = "latest"'],
	trace: "gopass-jsonapi",
};

/**
 * With its layer, every line of the piece is deployed as a line of its own (one
 * glued to the comment above it is not the statement). Without it, no trace of
 * it is deployed, its comment included.
 */
function expectPiece(content: string, piece: Piece, deployed: boolean): void {
	const lines = content.split("\n");
	for (const line of piece.lines) {
		expect(lines.includes(line), `${piece.name} as a line of its own`).toBe(deployed);
	}
	expect(content.includes(piece.trace), `${piece.name} leaves a trace`).toBe(deployed);
}

/** What a host of the given `kind` deploys at `target`. */
function deployedText(kind: HostKind, target: string): string {
	let content = "";
	withHost({ kind }, (run) => {
		run.apply();
		content = run.read(target);
	});
	return content;
}

describe("GUI layer inside shared files", () => {
	test.each(HOSTS)("$kind: gopass for every host, its browser bridge for none", ({ kind }) => {
		withHost({ kind }, (run) => {
			run.apply();
			expectPiece(run.read(MISE), GOPASS, true);
			expectPiece(run.read(MISE), GOPASS_JSONAPI, false);
		});
	}, TIMEOUT);

	test.each(HOSTS)("$kind: GUI layer $gui, mac layer $mac", ({ kind, gui, mac }) => {
		withHost({ kind }, (run) => {
			run.apply();
			for (const target of [OPTIONS, BOOTSTRAP, MISE]) expect(run.deployed(target), target).toBe(true);

			expectPiece(run.read(OPTIONS), CLIPBOARD, true);
			expectPiece(run.read(OPTIONS), OSC52, !gui);
			expectPiece(run.read(MISE), MAC_TOOLS, mac);
		});
	}, TIMEOUT);

	// The mise config has no GUI layer: from kind to kind its lines differ by
	// the mac tools and the comment above them only.
	test("on every kind, the mise config adds nothing over headless but the mac layer", () => {
		const headless = new Set(deployedText("headless", MISE).split("\n"));
		for (const { kind } of HOSTS) {
			const added = deployedText(kind, MISE).split("\n").filter((line) => !headless.has(line));
			const outsideMacLayer = added.filter((line) => !line.startsWith("#") && !MAC_TOOLS.lines.includes(line));
			expect(outsideMacLayer, kind).toEqual([]);
		}
	}, TIMEOUT);

	// nvim stands on its own: the GUI layer changes no line of its bootstrap.
	test("on every kind, nvim's bootstrap is the same file", () => {
		const bootstraps = new Set(HOSTS.map(({ kind }) => deployedText(kind, BOOTSTRAP)));
		expect(bootstraps.size).toBe(1);
	}, TIMEOUT);
});
