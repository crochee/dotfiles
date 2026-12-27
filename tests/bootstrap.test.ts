import { afterEach, describe, expect, test } from "bun:test";
import { cpSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { isolatedEnv, newTempRoot, removeHostRoots, withoutLocalOverride } from "./helpers/host";

// What the bootstrap asks the package manager for: its calls are the behaviour —
// first the bootstrap set, then the packages of the shell the host profile reports.

const REPO = join(import.meta.dir, "..");
const TIMEOUT = 120_000;

// gcc-libs: node 26 from mise links libatomic.so.1, absent from Arch's base set.
const BOOTSTRAP_SET = "pacman -S --needed --noconfirm git curl chezmoi mise gcc-libs";
const BASH = "pacman -S --needed --noconfirm bash-completion";
// macOS ships zsh and these cases do not run there: every zsh case installs zsh
// itself along with the plugins.
const ZSH =
  "pacman -S --needed --noconfirm zsh-autosuggestions zsh-syntax-highlighting zsh-history-substring-search zsh";

// install.sh takes its brew branch by absolute path: on macOS or a linuxbrew box
// the pacman shim below is never reached and a real `brew install` would run.
const realBrew = process.platform === "darwin" || existsSync("/home/linuxbrew/.linuxbrew/bin/brew");
const NOT_ON_BREW = "(not run where install.sh would reach a real brew)";

afterEach(removeHostRoots);

/** Single-quoted, for splicing a path into a generated shell script. */
const shq = (text: string) => `'${text.replaceAll("'", "'\\''")}'`;

/** The logged stand-in for `chezmoi init --apply`, which would deploy the dotfiles. */
const initCall = (copy: string) => `init --apply --source ${copy}`;

interface Bootstrap {
  /** The temp copy of the repo the script ran from. */
  copy: string;
  /** Every call the script made to a shim, in order. */
  calls: string[];
}

/**
 * Runs the real install/install.sh from a temp copy of the repo, HOME inside the
 * temp dir and the shims first on PATH. pacman and sudo only log their arguments,
 * so nothing is installed; the chezmoi shim answers like the real binary except
 * for init, which would apply the dotfiles and is logged instead of run.
 */
function bootstrap(override = "", gitConfig = ""): Bootstrap {
  const root = newTempRoot("bootstrap-");
  const copy = join(root, "repo");
  const bin = join(root, "bin");
  const home = join(root, "home");
  const calls = join(root, "calls.log");
  for (const dir of [bin, home]) mkdirSync(dir);

  cpSync(join(REPO, "install"), join(copy, "install"), { recursive: true });
  cpSync(join(REPO, "home"), join(copy, "home"), { recursive: true, filter: withoutLocalOverride });
  // chezmoi resolves --source <copy> to <copy>/home through this file.
  writeFileSync(join(copy, ".chezmoiroot"), readFileSync(join(REPO, ".chezmoiroot")));
  if (override) writeFileSync(join(copy, "home", ".chezmoidata", "local.yaml"), override);
  if (gitConfig) writeFileSync(join(home, ".gitconfig"), gitConfig);

  const real = Bun.which("chezmoi");
  if (!real) throw new Error("chezmoi is not on PATH");
  const log = `printf '%s\\n' "$*" >> ${shq(calls)}`;
  const shims: [string, string][] = [
    ["pacman", log],
    ["sudo", log],
    ["chezmoi", `if [ "$1" = init ]; then ${log}; exit 0; fi\nexec ${shq(real)} "$@"`],
  ];
  for (const [name, body] of shims) {
    writeFileSync(join(bin, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
  }

  const result = Bun.spawnSync(["bash", join(copy, "install", "install.sh")], {
    env: { ...isolatedEnv(home, bin), CHEZMOI: join(bin, "chezmoi") },
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const output = `${result.stdout.toString()}${result.stderr.toString()}`;
  if (result.exitCode !== 0) throw new Error(`install.sh exited ${result.exitCode}:\n${output}`);
  return { copy, calls: readFileSync(calls, "utf8").split("\n").filter(Boolean) };
}

describe("bootstrap", () => {
  test.skipIf(realBrew)(
    `a forced headless host: bootstrap set, bash-completion, then chezmoi init ${NOT_ON_BREW}`,
    () => {
      const run = bootstrap("chezmoi_host: headless\n");
      expect(run.calls).toEqual([BOOTSTRAP_SET, BASH, initCall(run.copy)]);
    },
    TIMEOUT,
  );

  test.skipIf(realBrew)(
    `a forced mac host on Linux: the zsh plugins plus zsh itself, because the OS, not the host profile, decides whether zsh is shipped; then chezmoi init ${NOT_ON_BREW}`,
    () => {
      const run = bootstrap("chezmoi_host: mac\n");
      expect(run.calls).toEqual([BOOTSTRAP_SET, ZSH, initCall(run.copy)]);
    },
    TIMEOUT,
  );

  test.skipIf(realBrew)(
    `a headless host overridden to zsh: the plugins plus zsh itself, then chezmoi init ${NOT_ON_BREW}`,
    () => {
      const run = bootstrap("chezmoi_host: headless\nchezmoi_shell: zsh\n");
      expect(run.calls).toEqual([BOOTSTRAP_SET, ZSH, initCall(run.copy)]);
    },
    TIMEOUT,
  );

  test.skipIf(realBrew)(
    `no override: every kind a Linux box detects speaks bash, so bootstrap set, bash-completion, then chezmoi init ${NOT_ON_BREW}`,
    () => {
      const run = bootstrap();
      expect(run.calls).toEqual([BOOTSTRAP_SET, BASH, initCall(run.copy)]);
    },
    TIMEOUT,
  );

  test.skipIf(realBrew)(
    `existing local identity keys are not appended again when only one key is missing ${NOT_ON_BREW}`,
    () => {
      const run = bootstrap(
        'name: "Local Name"\nemail: "local@example.com"\n',
        "[user]\n\tname = Git Name\n\temail = git@example.com\n",
      );
      const local = readFileSync(join(run.copy, "home", ".chezmoidata", "local.yaml"), "utf8");
      expect(local.match(/^name:/gm)).toHaveLength(1);
      expect(local.match(/^email:/gm)).toHaveLength(1);
      expect(local).not.toContain("Git Name");
    },
    TIMEOUT,
  );
});
