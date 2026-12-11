# The teams pilot (xmsg-lywe.2) on cortex

The pilot runs as a second xmsg daemon and a second xmsg-executor for sini on
cortex, beside the main pair, plus a loopback test Mission Control. The
configuration is
`modules/den/aspects/applications/dev/ai/agents/xmsg-pilot.nix`. It's included
in cortex's `sini` includes, with the host side `xmsg-pilot-host` in cortex's
host includes.

| Unit (user)           | What                                                                      | Where                                                                                                 |
| --------------------- | ------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------- |
| `xmsg-pilot`          | `xmsg serve` as `sini-pilot.cortex` (scratch-CA certificate)              | sockets `/run/user/1000/xmsg-pilot/`, state `~/.local/state/xmsg-pilot/`, federation `127.0.0.1:7789` |
| `xmsg-executor-pilot` | SAFE executor: `pilot-parent` (Claude Sonnet) and `pilot-codex` (up to 2) | state `~/.local/state/xmsg-executor-pilot/`, runtime `/run/user/1000/xmsg-executor-pilot/`            |
| `xmsg-mc-pilot`       | test Mission Control, its only source the pilot daemon                    | `https://127.0.0.1:9431`, state `~/.local/state/xmsg-mc-pilot/`                                       |

The scratch repository is `~/Documents/repos/sini/.scratch/lywe-pilot/repo`.
Teammate worktrees go in `.../lywe-pilot/worktrees`.

## Sign in to the test Mission Control

```sh
ssh -L 9431:127.0.0.1:9431 cortex
# then open https://localhost:9431 and accept the scratch web certificate
```

The Kanidm client is `mission-control-pilot` (provisioned from axon-01), and the
allowlist is the live Mission Control's.

## Teardown at the pilot's close

1. Record the pilot's evidence first: the executor journal, and the
   `executor_forward_audit` rows in `~/.local/state/xmsg-pilot/xmsg.db`.
2. In `modules/den/hosts/cortex.nix`, remove:
   - `applications.dev.ai.agents.xmsg-pilot` from `sini`'s includes;
   - `applications.dev.ai.agents.xmsg-pilot-host` from the host includes;
   - `applications.dev.ai.agents.xmsg-pilot.testMissionControl`.

   With no host left on `testMissionControl`, the Kanidm client
   `mission-control-pilot` drops out of axon-01's provisioning.

3. Run `agenix rekey -a`. It deletes the pilot's rekeyed copies on cortex and
   axon-01. Then delete
   `.secrets/env/prod/oidc/mission-control-pilot-oidc-client-secret.age`, run
   `nixidy-sync`, and commit.
4. Deploy cortex and axon-01. Home Manager stops and removes the three user
   units.
5. On cortex, as sini, remove the pilot's state. This includes the scratch PKI,
   whose CA key was never kept:

   ```sh
   rm -r ~/.local/state/xmsg-pilot ~/.local/state/xmsg-executor-pilot ~/.local/state/xmsg-mc-pilot \
     ~/Documents/repos/sini/.scratch/lywe-pilot
   ```

6. Check that the main daemon's `xmsg doctor` is unchanged, and that the live
   Mission Control roster never listed `sini-pilot.cortex` or `mc-pilot.cortex`.
