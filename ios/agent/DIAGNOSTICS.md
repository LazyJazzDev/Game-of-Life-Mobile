# Physical-device Agent diagnostics

Normal iOS builds leave `GOL_AGENT_DIAGNOSTICS=OFF`. Enable this CMake option only for a developer-installed test build. `LONGMARCH_AGENT_SMOKE` then starts a task with an empty transient canvas, a fresh Agent process/history and a newly cleared `tmp/AgentDiagnostic` directory. User patterns and the last ordinary canvas are not deleted or overwritten. Start a new process for each independent test.

On HarmonyOS, the equivalent `agentSmoke` Ability parameter is accepted by debug builds. Diagnostic patterns and templates live under `files/agent-diagnostic`; they are cleared on the next diagnostic launch. Ordinary saved data remains separate.

Copy diagnostic patterns/templates before starting another test. Both platforms write `AgentProgress.json` and final `AgentSmoke.json` into their app-accessible files/Documents directory. These contain model output and tool arguments/results; keep raw evidence local unless intentionally reviewing it for publication. A successful `task_complete` result is a model claim, not an independent correctness test.

For Python environment isolation on iOS, `LONGMARCH_RESEARCH_SELFTEST` runs supplied generic Python code and writes `ResearchSelftest.json`. Use it to distinguish runtime loading, script errors and calculation cost. Research workers report initialization and execution timeouts separately. Never insert answers or task-specific constructions through this diagnostic entry during an Agent evaluation.

Screen auto-lock is disabled only during a diagnostic Agent run and restored when it finishes. Tool-loop tests, generic RLE/HashLife tests and native Agent tests supplement physical-device evaluation; compilation alone does not establish task success.

`LONGMARCH_RESEARCH_RECOVERY_SELFTEST=1` checks invalid result rejection and the WebKit invalidation/reload path on an iOS device. It writes `ResearchRecoverySelftest.json`. The invalidation is explicitly simulated; it does not claim to reproduce an operating-system process kill. Retained research documents must survive the reload.

Python runtime initialization automatically retries one alternate pinned-version source in a fresh worker. Each source has a 60-second initialization allowance; user code gets a separate 60 seconds and is never replayed automatically after execution begins. Results report `runtime_sources_tried`. Cancellation also prevents a pending initialization retry.
