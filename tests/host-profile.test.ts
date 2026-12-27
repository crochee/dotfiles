import { afterEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
	type HostKind,
	type HostOptions,
	type HostRun,
	detectKind,
	hasGuiStack,
	removeHostRoots,
	withHost,
} from "./helpers/host";

afterEach(removeHostRoots);

// The whole files of the GUI layer: a headless machine gets none of them, and
// a machine with the layer gets nothing a headless one lacks outside them.
const GUI_LAYER = [".config/wezterm/"] as const;
// Targets every host keeps, whatever its kind or shell, so an over-eager ignore
// shows up as a failure. The mise config is under .config, like the ignored
// wezterm dir, so it also catches an ignore pattern too wide.
const CORE_TARGETS = [
	".gitconfig",
	".config/mise/config.toml",
] as const;
// The rc and init file of each dialect: a host gets its own and not the other's.
const SHELL_FILES = {
	bash: [".bashrc", ".system/shell.bash.sh"],
	zsh: [".zshrc", ".system/shell.zsh.sh"],
} as const;

// One row per host: what local.yaml forces, the dialect that follows, and
// whether the host has the GUI layer.
const HOSTS: { name: string; opts: HostOptions; shell: keyof typeof SHELL_FILES; gui: boolean }[] = [
	{ name: "headless", opts: { kind: "headless" }, shell: "bash", gui: false },
	{ name: "wsl", opts: { kind: "wsl" }, shell: "bash", gui: true },
	{ name: "linux", opts: { kind: "linux" }, shell: "bash", gui: true },
	{ name: "mac", opts: { kind: "mac" }, shell: "zsh", gui: true },
	{ name: "headless, shell zsh", opts: { kind: "headless", shell: "zsh" }, shell: "zsh", gui: false },
];

// The GUI kinds, each with the dialect a headless host shares with it, then
// the detected kind.
const GUI_HOSTS: { name: string; opts: HostOptions; shell: "bash" | "zsh" }[] = [
	{ name: "wsl", opts: { kind: "wsl" }, shell: "bash" },
	{ name: "linux", opts: { kind: "linux" }, shell: "bash" },
	{ name: "mac", opts: { kind: "mac" }, shell: "zsh" },
	{ name: "detected", opts: {}, shell: detectKind() === "mac" ? "zsh" : "bash" },
];

const INVALID = [
	{ key: "chezmoi_host", value: "desktop", valid: ["headless", "wsl", "mac", "linux"] },
	{ key: "chezmoi_shell", value: "fish", valid: ["bash", "zsh"] },
];

/** A machine as the profile reads it: chezmoi's OS and kernel release. */
interface Machine {
	os: string;
	osrelease: string;
}

// Machines whose kind the OS and kernel release fix, whatever the test
// machine's GUI stack: macOS carries no kernel map, and the WSL2 kernel is
// the one this profile was developed on.
const FIXED_MACHINES: (Machine & { name: string; kind: HostKind })[] = [
	{ name: "macOS", os: "darwin", osrelease: "", kind: "mac" },
	{ name: "a Microsoft kernel", os: "linux", osrelease: "6.18.58.1-microsoft-standard-WSL2", kind: "wsl" },
];
// A Linux host without a Microsoft kernel: only its GUI stack decides between linux and headless.
const PLAIN_LINUX: Machine = { os: "linux", osrelease: "6.8.0-generic" };

const TIMEOUT = 120_000;

/** The error `fn` throws; fails the test when it throws nothing. */
function failureOf(fn: () => void): string {
	try {
		fn();
	} catch (error) {
		return String(error);
	}
	throw new Error("expected the call to throw");
}

/**
 * The profile's kind once the machine's data is replaced: chezmoi's OS and
 * kernel release become the machine's, while the GUI stack stays the test
 * machine's own.
 */
function kindOn(run: HostRun, machine: Machine): string {
	return run.render(
		`{{ $d := deepCopy . }}{{ $_ := set $d "chezmoi" (dict "os" "${machine.os}" "kernel" (dict "osrelease" "${machine.osrelease}")) }}{{ template "host" $d }}{{ $d.host.kind }}`,
	);
}

function applyAndExpect(run: HostRun, shell: keyof typeof SHELL_FILES, gui: boolean): void {
	run.apply();
	for (const target of GUI_LAYER) expect(run.deployed(target), target).toBe(gui);
	for (const target of SHELL_FILES[shell]) expect(run.deployed(target), target).toBe(true);
	for (const target of SHELL_FILES[shell === "bash" ? "zsh" : "bash"]) {
		expect(run.deployed(target), target).toBe(false);
	}
	for (const target of CORE_TARGETS) expect(run.deployed(target), target).toBe(true);
}

/** The files a host deploys. */
function filesOf(opts: HostOptions): string[] {
	let files: string[] = [];
	withHost(opts, (run) => {
		run.apply();
		files = run.files();
	});
	return files;
}

/** What a host deploys on top of a headless one of its dialect: its GUI layer, when it has one. */
function guiExtras(opts: HostOptions, shell: "bash" | "zsh"): string[] {
	const headless = new Set(filesOf({ kind: "headless", shell }));
	return filesOf(opts).filter((file) => !headless.has(file));
}

describe("host profile", () => {
	test.each(HOSTS)("$name: $shell files, GUI layer $gui", ({ opts, shell, gui }) => {
		withHost(opts, (run) => applyAndExpect(run, shell, gui));
	}, TIMEOUT);

	test.each(GUI_HOSTS)("$name: nothing outside the GUI layer is deployed that a headless host lacks", ({ opts, shell }) => {
		for (const file of guiExtras(opts, shell)) {
			expect(GUI_LAYER.some((prefix) => file.startsWith(prefix)), file).toBe(true);
		}
	}, TIMEOUT);

	test("with no kind mentioned, the profile reports what the oracle detects", () => {
		withHost({}, (run) => {
			expect(run.render('{{ template "host" . }}{{ .host.kind }}')).toBe(detectKind());
		});
	}, TIMEOUT);

	test("with no kind mentioned, the raw GUI-stack signal is what the oracle computes on this machine", () => {
		withHost({}, (run) => {
			expect(run.render('{{ template "host" . }}{{ .host.gui_stack }}')).toBe(String(hasGuiStack()));
		});
	}, TIMEOUT);

	test("with no kind mentioned, a plain Linux host is headless without a GUI stack and linux with one", () => {
		withHost({}, (run) => {
			const guiStack = run.render('{{ template "host" . }}{{ .host.gui_stack }}') === "true";
			expect(kindOn(run, PLAIN_LINUX)).toBe(guiStack ? "linux" : "headless");
		});
	}, TIMEOUT);

	test.each(FIXED_MACHINES)("with no kind mentioned, $name is detected as $kind", ({ kind, ...machine }) => {
		withHost({}, (run) => {
			expect(kindOn(run, machine)).toBe(kind);
		});
	}, TIMEOUT);

	test("an X server binary on PATH is the GUI stack: gui_stack is true and a plain Linux host is linux", () => {
		const bin = mkdtempSync(join(tmpdir(), "host-profile-bin-"));
		try {
			writeFileSync(join(bin, "Xorg"), "#!/bin/sh\n", { mode: 0o755 });
			withHost({ extraPath: bin }, (run) => {
				expect(run.render('{{ template "host" . }}{{ .host.gui_stack }}')).toBe("true");
				expect(kindOn(run, PLAIN_LINUX)).toBe("linux");
			});
		} finally {
			rmSync(bin, { recursive: true, force: true });
		}
	}, TIMEOUT);

	test.each(INVALID)("an invalid $key fails the apply, naming the valid ones", ({ key, value, valid }) => {
		withHost({ override: `${key}: ${value}\n` }, (run) => {
			const failure = failureOf(() => run.apply());
			for (const word of [key, value, ...valid]) expect(failure, word).toContain(word);
		});
	}, TIMEOUT);

	test("a stale chezmoi_headless key changes nothing", () => {
		withHost({ kind: "wsl", override: "chezmoi_headless: true\n" }, (run) => {
			applyAndExpect(run, "bash", true);
		});
	}, TIMEOUT);
});
