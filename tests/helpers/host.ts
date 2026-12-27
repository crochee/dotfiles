import {
	cpSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readdirSync,
	readFileSync,
	rmSync,
	statSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { delimiter, join } from "node:path";

const SOURCE_ROOT = join(import.meta.dir, "..", "..", "home");

const X_SERVERS = ["Xorg", "X", "Xwayland"] as const;
const SESSION_DIRS = ["/usr/share/xsessions", "/usr/share/wayland-sessions"] as const;

export type HostKind = "headless" | "wsl" | "mac" | "linux";

export interface HostOptions {
	/** Written into the copy's .chezmoidata/local.yaml as `chezmoi_host`; omitted = not mentioned (detect). */
	kind?: HostKind;
	/** Likewise `chezmoi_shell`. */
	shell?: "bash" | "zsh";
	/** Extra raw lines appended to that file. */
	override?: string;
	/** Prepended to PATH for every chezmoi call. */
	extraPath?: string;
}

export interface HostRun {
	/** `chezmoi apply --exclude scripts`; throws with the output on non-zero. */
	apply(): void;
	/** Absolute path of the destination root (the temporary HOME). */
	destination(): string;
	/** Every file deployed, as a path relative to the destination root. */
	files(): string[];
	deployed(target: string): boolean;
	read(target: string): string;
	/** `chezmoi diff --include scripts`: lists the hooks that would run, runs none. */
	hookPlan(): string;
	/** `chezmoi execute-template <body>`; bodies start with `{{ template "host" . }}`. */
	render(body: string): string;
}

const roots: string[] = [];

/**
 * Removes every temp dir `newTempRoot` created in the test that just ended. Each
 * test file registers it with `afterEach(removeHostRoots)`: bun binds a hook
 * to the file whose evaluation registered it, so a hook registered in this
 * helper would run for the first file to load it only.
 */
export function removeHostRoots(): void {
	for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
}

/** A temp dir that `removeHostRoots` deletes at the end of the test; `prefix` ends in a dash. */
export function newTempRoot(prefix: string): string {
	const root = mkdtempSync(join(tmpdir(), prefix));
	roots.push(root);
	return root;
}

/** Copy filter for a copy of the source tree: the per-machine override holds secrets, so it is never copied. */
export function withoutLocalOverride(from: string): boolean {
	return !from.endsWith(join(".chezmoidata", "local.yaml"));
}

/**
 * The environment for a process that must not reach the real machine: HOME and
 * the four XDG dirs inside `home`, `extraPath` first on PATH when given.
 */
export function isolatedEnv(home: string, extraPath?: string): NodeJS.ProcessEnv {
	return {
		...process.env,
		HOME: home,
		XDG_CONFIG_HOME: join(home, ".config"),
		XDG_DATA_HOME: join(home, ".local/share"),
		XDG_CACHE_HOME: join(home, ".cache"),
		XDG_STATE_HOME: join(home, ".local/state"),
		PATH: extraPath ? `${extraPath}${delimiter}${process.env.PATH}` : process.env.PATH,
	};
}

/**
 * Copies the source state to a temp dir and runs the real `chezmoi` against it, with HOME and
 * the XDG dirs inside the temp dir. The per-machine override holds secrets, so the copy never
 * includes it; the helper writes its own file there from `opts`.
 */
export function withHost<T>(opts: HostOptions, fn: (run: HostRun) => T): T {
	const root = newTempRoot("host-profile-");
	const source = join(root, "src");
	const destination = join(root, "dest");
	const fakeHome = join(root, "home");
	for (const dir of [destination, fakeHome]) mkdirSync(dir, { recursive: true });

	cpSync(SOURCE_ROOT, source, { recursive: true, filter: withoutLocalOverride });
	const override = [
		opts.kind && `chezmoi_host: ${opts.kind}`,
		opts.shell && `chezmoi_shell: ${opts.shell}`,
		opts.override,
	]
		.filter(Boolean)
		.join("\n");
	writeFileSync(join(source, ".chezmoidata", "local.yaml"), `${override}\n`);

	const env = isolatedEnv(fakeHome, opts.extraPath);

	const chezmoi = (args: string[]): string => {
		const result = Bun.spawnSync(["chezmoi", ...args], { env, stdout: "pipe", stderr: "pipe" });
		const output = `${result.stdout.toString()}${result.stderr.toString()}`;
		if (result.exitCode !== 0) {
			throw new Error(`chezmoi ${args.join(" ")} failed (${result.exitCode}):\n${output}`);
		}
		return output;
	};

	return fn({
		apply: () => {
			chezmoi(["--source", source, "--destination", destination, "apply", "--exclude", "scripts"]);
		},
		destination: () => destination,
		files: () => walk(destination),
		deployed: (target) => existsSync(join(destination, target)),
		read: (target) => readFileSync(join(destination, target), "utf8"),
		hookPlan: () =>
			chezmoi(["--source", source, "--destination", destination, "diff", "--include", "scripts"]),
		render: (body) => chezmoi(["--source", source, "execute-template", body]),
	});
}

/** Independent oracle for the profile's detection, computed with Node instead of the template. */
export function detectKind(): HostKind {
	if (process.platform === "darwin") return "mac";
	const osrelease = "/proc/sys/kernel/osrelease";
	if (existsSync(osrelease) && /microsoft/i.test(readFileSync(osrelease, "utf8"))) return "wsl";
	return hasGuiStack() ? "linux" : "headless";
}

/** The raw Linux signal that makes a host `linux` rather than `headless`. */
export function hasGuiStack(): boolean {
	if (SESSION_DIRS.some((dir) => existsSync(dir))) return true;
	return (process.env.PATH ?? "")
		.split(delimiter)
		.filter(Boolean)
		.some((dir) => X_SERVERS.some((name) => isExecutable(join(dir, name))));
}

/** Every file under `dir`, by path relative to it. */
function walk(dir: string, relative = ""): string[] {
	const files: string[] = [];
	for (const entry of readdirSync(join(dir, relative))) {
		const path = join(relative, entry);
		if (statSync(join(dir, path)).isDirectory()) files.push(...walk(dir, path));
		else files.push(path);
	}
	return files.sort();
}

function isExecutable(path: string): boolean {
	const stat = statSync(path, { throwIfNoEntry: false });
	return stat !== undefined && stat.isFile() && (stat.mode & 0o111) !== 0;
}
