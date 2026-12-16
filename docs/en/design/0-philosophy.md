## 0. Philosophy, Feature Admission Gate & Anti-Bloat Red Lines

Hanu keeps the soul of FreeHand while strengthening three dimensions:

- **Minimal for the model**: Shell, Memory, and Meter — minimal host interference.
- **Friendly for humans**: A comfortable TUI, high information density, clear execution visibility, and instant intervention.
- **Rigorous for the system**: Reliable persistence, recovery, retries, cancellation, and side-effect management.

> **The model owns decisions, the user owns control, and the host owns factual reliability.**

**Feature Admission Gate (ask all three before adding any feature; three "no"s = reject):**

1. Is this a problem the model cannot solve on its own?
2. Is this necessary for a human to understand or control the agent?
3. Is this a responsibility the host must own to guarantee correctness?

**Architectural Precedence & Engineering Red Lines:**

1. **Proven hot-path performance exemption (sole exception) > Isomorphic unification (highest default) > Functional core / imperative shell**.
2. **Zero wire bleed & zero reverse dependencies**: API wire fields (`previous_response_id`, `prompt_cache_key`, `encrypted_content`, `reasoning_content`), HTTP/WS details, `libvaxis` types, and terminal escape sequences must never leak into the L0/L2 core; enforced at compile time by the `build.zig` module DAG.
3. **Zero fake abstractions & zero pseudo-dual-mode**: No 1-impl forwarding wrappers (e.g., a custom `Canvas` wrapping `libvaxis`), no speculative mode switches (e.g., dual `inline|alt` layout engines), no exposing internal queue/buffer sizes as config options, no `*_with` test hooks in production code, and zero global mutable state.
4. **Side channels never veto the main path**: The link task owns WS keepalive. Hanu can drop Bash previews and headless heartbeats rather than wait for a slow reader.
5. **V0 Non-Goals**: No command approval modals, no sandbox cage, no 20 specialized tools, no black-box automatic compaction, and no embedded scripting VM.

---

