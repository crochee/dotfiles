# Hard gates — always apply

Enforced by the dotfiles repo for every code change, main thread and subagents alike.

1. **No code without a failing test.** Write the test that fails for the reason you
   expect before writing the implementation. If an honest test is impractical, say so
   and let the human decide — never skip silently.
2. **A change is done only when `crapper` and `dryer` pass**, run from the project
   root. Thresholds belong to the tools, not to the change. The gate binds the
   languages they parse; the failing-test rule binds everywhere.
3. **Never silence a gate in place** (`# noqa` and friends). Fix the cause, split the
   function, or surface the exception for a human decision.
4. **`mutator` is on demand**, not part of the gate — it reruns the test suite once
   per mutant.
