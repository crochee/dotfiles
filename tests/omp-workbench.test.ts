import { cpSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { afterAll, describe, expect, test } from "bun:test";
import { newTempRoot, removeHostRoots } from "./helpers/host";

const EXTENSION = join(import.meta.dir, "..", "home", "private_dot_omp", "private_agent", "extensions", "omp-workbench");

// The extension imports two omp packages at run time. The temp copy gets stubs
// for exactly what it imports, so a new run-time import fails here, not in omp.
// Nothing below the registration seam runs in this file, so every stub throws.
const STUBS: Readonly<Record<string, string>> = {
	"@oh-my-pi/pi-coding-agent/package.json": JSON.stringify({
		name: "@oh-my-pi/pi-coding-agent",
		type: "module",
		exports: { ".": "./index.js" },
	}),
	"@oh-my-pi/pi-coding-agent/index.js": `
export class FileSessionStorage {
	constructor() {
		throw new Error("stub: the session store must not open at registration");
	}
}
export function listAllSessions() {
	throw new Error("stub: the session scanner must not run at registration");
}
export function listSessions() {
	throw new Error("stub: the session scanner must not run at registration");
}
`,
	"@oh-my-pi/pi-tui/package.json": JSON.stringify({
		name: "@oh-my-pi/pi-tui",
		type: "module",
		exports: { "./text/width": "./text/width.js" },
	}),
	"@oh-my-pi/pi-tui/text/width.js": `
export function replaceTabs() {
	throw new Error("stub: text width must not run at registration");
}
export function truncate() {
	throw new Error("stub: text width must not run at registration");
}
export function visibleWidth() {
	throw new Error("stub: text width must not run at registration");
}
export function wrap() {
	throw new Error("stub: text width must not run at registration");
}
`,
};

interface Registration {
	name: string;
	description: string;
}

interface Registrations {
	commands: Registration[];
	shortcuts: Registration[];
	labels: string[];
}

/** The omp API an extension sees, reduced to the three calls that put something on screen. */
interface FakeApi {
	setLabel(label: string): void;
	registerCommand(name: string, options: { description: string }): void;
	registerShortcut(name: string, options: { description: string }): void;
}

/** A temp copy of the extension's sources with the stub `node_modules` beside them. */
function copyExtension(): string {
	const root = newTempRoot("omp-workbench-");
	cpSync(join(EXTENSION, "src"), join(root, "src"), { recursive: true });
	for (const [path, content] of Object.entries(STUBS)) {
		mkdirSync(dirname(join(root, "node_modules", path)), { recursive: true });
		writeFileSync(join(root, "node_modules", path), content);
	}
	return root;
}

/**
 * Imports the copied entry and calls it with an API that records what it
 * registers. The import is dynamic because the path is only known at run
 * time: it is the temp copy, so omp's packages resolve to the stubs beside it
 * rather than to whatever this machine has installed.
 */
async function load(): Promise<Registrations> {
	const root = copyExtension();
	const entry = (await import(join(root, "src", "index.ts"))).default as (pi: FakeApi) => void;
	const registrations: Registrations = { commands: [], shortcuts: [], labels: [] };
	entry({
		setLabel: label => registrations.labels.push(label),
		registerCommand: (name, { description }) => registrations.commands.push({ name, description }),
		registerShortcut: (name, { description }) => registrations.shortcuts.push({ name, description }),
	});
	return registrations;
}

let loaded: Promise<Registrations> | undefined;

/** One load for the whole file: the copy is made on first use and removed after the last test. */
function registered(): Promise<Registrations> {
	loaded ??= load();
	return loaded;
}

afterAll(removeHostRoots);

describe("omp-workbench at the registration seam", () => {
	test("registers exactly one command, `workbench`", async () => {
		const { commands } = await registered();
		expect(commands.map(command => command.name)).toEqual(["workbench"]);
	});

	test("registers no shortcut, so `/workbench` is the only way in", async () => {
		const { shortcuts } = await registered();
		expect(shortcuts).toEqual([]);
	});

	test("labels the extension `Workbench`", async () => {
		const { labels } = await registered();
		expect(labels).toEqual(["Workbench"]);
	});
});
