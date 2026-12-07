# Durable Agent OS iOS Fixture Provenance

- Backend worktree: `aidrobe/.claude/worktrees/durable-agent-os-v2.1`
- Backend branch: `feat/durable-agent-os-v2.1`
- Backend base commit: `14b4d1276af6c59bacad15f5ef9b7670e0728947`
- Source worktree had uncommitted Durable Agent OS changes when copied on 2026-12-05.
- Copy direction: backend worktree to iOS test fixtures; backend was read-only.

| Backend source | SHA-256 |
|---|---|
| `contracts/durable-profile/frontend-tools.json` | `20f0369c83002efd4c470ce248ee806b9fa114b54b6d1d94eae76d3dc51cefc0` |
| `contracts/durable-profile/tool-manifest.schema.json` | `e85d843f85f703b98a1d3468e509a95fd304ed6b1107c8391dc40ba9c2f9194d` |
| `contracts/durable-profile/delivery-profile.schema.json` | `131cc16a33f4cf0b32e3992bbe56df5cce1914071d170125df42197e73ba9a41` |
| `contracts/durable-profile/envelope.proto` | `cc5ed93a1441a2e40f151d424fb118f96fc9e5f1438e085c62c33edb60d928cb` |

| `contracts/fixtures/http/exchanges.json` | `a19ae69917dc88f9c9dd1735c888746e8f45efde6eeb144e49fc9e366458d0e3` |
| `contracts/fixtures/scenarios/README.md` | `ce7c7313964ae84f61daff1cfa7e647d4013b0aea9d6601ce47ea2bb04dd7589` |
| `contracts/fixtures/scenarios/verified-stream-error.json` | `98d9591c3506eaeafbe1f2ec0fa6b3b2e093df18cbf7f36bf4a14d0287d824cb` |

Backend-only DAG/plugin/provider fixtures remain in the backend contract tree.