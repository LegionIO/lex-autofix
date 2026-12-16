# lex-autofix

Autonomous error fix agent for LegionIO. Subscribes to structured exception events from the `legion.logging` exchange, batches and deduplicates errors by fingerprint, triages them via LLM, manages GitHub issues, and opens PRs with automated code fixes.

## Architecture

```
legion.logging exchange
  legion.logging.exception.warn.#  ─┐
  legion.logging.exception.error.# ─┼─> autofix.ingest queue --> [LogConsumer] --> [BatchBuffer]
  legion.logging.exception.fatal.# ─┘                                                    │
                                                                                          ▼
                                                                               [Pipeline Runner]
                                                                          triage -> diagnose -> fix -> ship
```

### Event Payload

Each consumed message is a structured exception payload with the following fields:

| Field | Description |
|---|---|
| `exception_class` | Ruby exception class name (e.g. `NoMethodError`) |
| `message` | Exception message string |
| `backtrace` | Array of backtrace lines |
| `caller_file` | Source file where the exception originated |
| `caller_line` | Line number within `caller_file` |
| `caller_function` | Method name at the call site |
| `gem_name` | Name of the gem that raised the exception |
| `gem_version` | Version of that gem |
| `component_type` | Component type (runner, actor, helper, etc.) |
| `error_fingerprint` | Stable hash for deduplication across occurrences |
| `handled` | Whether the exception was caught and handled |
| `lex` | Extension name (used as suggested repo target) |
| `user` | Identity of the user or caller at the time of the error |
| `task_id` | Task ID if the error occurred within a task |
| `conversation_id` | Conversation ID if the error occurred during a chat session |

### BatchBuffer

Events are grouped by `error_fingerprint` (falling back to `lex:exception_class` when no fingerprint is present). A flush is triggered when any group reaches `batch.count_threshold` events or the `batch.window_seconds` time window elapses.

### Pipeline

`handle_log_event` checks the fingerprint cache before buffering:

- `autofix:wip:<fingerprint>` — a fix is in progress; skip
- `autofix:fixed:<fingerprint>` — already resolved; skip

Only active when `autofix.enabled` is exactly `true`, with an explicit GitHub organization and repository allowlist.

The publication boundary uses Privatecore's offline pattern detector and irreversible redaction. Pattern detection covers configured formats only; it is not a complete PHI detector, and values that cannot be sanitized fail closed.

Source reads and model edits must stay inside the temporary checkout; traversal, escaping symlinks and `.git` paths are rejected. Only existing tracked `edited_files` are staged and committed, after checking the final diff for detected private data. Direct `ship` / `commit_and_push` callers must supply that list. Fetch and effective push URLs must resolve to the same explicitly permitted GitHub repository.

## Installation

Add to your Gemfile:

```ruby
gem 'lex-autofix'
```

## Configuration

Configuration remains under top-level `autofix`, not `extensions.autofix`. Registered defaults fill missing values without overriding explicit user policy.

| Setting | Default | Purpose |
|---------|---------|---------|
| `autofix.enabled` | `false` | Exact opt-in required before buffering, triage, fixing, or publication |
| `autofix.batch.window_seconds` | `300` | Time window before batch flush |
| `autofix.batch.count_threshold` | `3` | Error count per group to trigger flush |
| `autofix.llm.max_retries` | `3` | Max LLM fix attempts before issue-only |
| `autofix.github.token` | `nil` | GitHub PAT (supports `vault://`) |
| `autofix.github.org` | required | Explicit GitHub organization; no public default |
| `autofix.github.repositories` | required | Exact repository-name allowlist |
| `autofix.checkout_dir` | `~/.legionio/autofix/` | Temp directory for repo checkouts |

## License

MIT
