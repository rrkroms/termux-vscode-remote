# Source and installed structure

The following is the target structure for the Bash implementation. The entry point, the `common`/`cli`/`diagnostics`/`platform`/`state`/`transaction`/`backup`/`runtime`/`ssh` modules, and the test harness exist; remaining planned files are added as they are implemented. Names may be adjusted only through a documented decision.

## 1. Repository tree

```text
termux-vscode-remote/
├── tvr
├── README.md
├── AGENTS.md
├── LICENSE
├── docs/
│   ├── 00_DOCS_INDEX.md
│   ├── TESTING.md
│   └── ...
├── lib/
│   ├── common.sh
│   ├── cli.sh
│   ├── platform.sh
│   ├── runtime.sh
│   ├── ssh.sh
│   ├── server.sh
│   ├── compatibility.sh
│   ├── backup.sh
│   ├── transaction.sh
│   ├── state.sh
│   └── diagnostics.sh
├── profiles/
│   └── launchers/
│       └── <profile-id>.profile
├── tests/
│   ├── run.sh
│   ├── fixtures/
│   │   ├── sshd/
│   │   ├── launchers/      # synthetic fixtures only; no Microsoft payload
│   │   ├── state/
│   │   └── package-manager/
│   └── test-*.sh
└── scripts/
    ├── install.sh
    └── package.sh
```

The launcher profiles are reviewed project data. Their parser must treat them as non-executable data and must never `source` them.

## 2. Installed layout

```text
$PREFIX/bin/tvr
$PREFIX/lib/tvr/
  common.sh
  modules/*.sh
  profiles/launchers/*.profile

$HOME/.config/tvr/
  config.v1

$HOME/.local/state/tvr/
  state.v1
  ownership.v1
  transactions/<transaction-id>/manifest.v1
  backups/<backup-id>/{original,manifest.v1}
  locks/mutation/owner.v1
  logs/tvr.log

The backups layout is flat (one directory per backup id; resource type and
logical path live in the manifest), matching `DATA_CONTRACTS.md` §1 — the
declared source of truth for on-disk formats. `state.v1`,
`ownership.v1`, the transaction engine and the backup engine exist since
the transaction engine exists; `logs/` is not yet implemented.
```

The package manager and installed script must define one canonical module path. The entry point must not infer its path from the caller's current working directory. The installer should set an immutable install root based on the location of the `tvr` executable and validate it before loading modules.

## 3. Entry point responsibilities

`./tvr` should do only:
1. establish its own physical installation path;
2. check Bash version;
3. set safe process-local defaults (including restrictive `umask` where appropriate);
4. load trusted installed modules by absolute path;
5. dispatch command arguments;
6. normalize exit codes and cleanup.

It must not execute a command string assembled from input or load state as shell code.

## 4. Module dependency direction

```text
entry point
    |
    v
cli -> command handlers
          |
          +--> platform
          +--> compatibility
          +--> state
          +--> transaction
                  |
                  +--> backup
                  +--> runtime
                  +--> ssh
                  +--> server
          |
          +--> diagnostics
```

Low-level common helpers should not import command handlers. Managers should return explicit status codes and safe result values rather than print uncontrolled output that the CLI cannot interpret.

## 5. Shell module interface

Each module defines a documented prefix for function names (`tvr_platform_*`, `tvr_ssh_*`, and so on). Avoid generic global names. Functions should accept arguments rather than mutate many global variables. If a function must return structured data, use a documented output file/temporary record or a tightly controlled stdout format; don't abuse whitespace-delimited output for paths that may contain spaces.

## 6. Test structure

Tests run from repository fixtures and temporary directories. They never modify the active Termux SSH daemon, user's shell files, or real `.vscode-server` tree. Integration tests are separate, explicitly opt-in and run only on disposable or consented test environments.


## 7. Public fixture and test-data boundary

Public launcher fixtures are synthetic and contain only the minimum structural patterns needed to exercise the parser. The exact Microsoft launcher captured from a local installation is kept in maintainer-local QA storage unless a licensing review explicitly permits publication. It is never required for ordinary users to download from TVR. See `TESTING.md` and R-23.
