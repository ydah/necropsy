# Changelog

All notable changes to Necropsy are documented in this file.

## Unreleased

- Read NDJSON graph reports in `diff`, `feedback`, `plan`, `patch` and
  `verify`. Stream YAML without aliases so saved graphs can be read back.
- Reuse graph indexes across candidate comparisons in `diff`. Explain
  incompatible report filters and partial findings in `validation.reasons`.
  Extract one Git revision at a time and preserve long names in Git archives.
- Keep structured `check` output readable on success, baseline review,
  ratchet failures and quarantine expiry. Handle nested project roots and
  non-ASCII filenames in `check --diff-base`.
- Reuse the scan cache after timestamp-only changes. Expose the cache
  status with `analyze --profile` and rescan after incomplete cache writes
  or transient source read failures.
- Track named `Class.new` and `Module.new` declarations. Follow the
  instance and singleton hooks for defining, removing and undefining methods.
  Resolve `define_method` on known classes, modules and singleton classes.
- Track `String()`, interpolation, `Array()`, `Hash()` and `&callback`
  conversions on known factory results. Follow callback arguments through
  defaults, aliases, `super`, method objects and wrappers that forward
  positional or keyword arguments.
  Trace simple lambda calls, local array and hash updates, and splats of
  returned collections. Account for keyword hashes passed as positional
  arguments across forwarding methods.
- Follow implicit conversions in loops, splats, parallel assignment and
  block arguments. Track `Comparable`, `case` matchers and `method_missing`.
- Track when readers consume lazy enumerators, including nested `chain`,
  `zip`, `enum_for` and `to_enum` calls. Respect known limits and overrides.
- Protect definitions used by aliases, visibility changes, method removals
  and module functions. Keep helpers reachable from template and scheduler
  references out of removal previews.
- Follow Ruby inheritance and mixin callbacks, including `Class.new(self)`.
  Track test-only mixins through shared callers while keeping production
  lookup independent of test setup.
- Resolve calls in `class_eval` and `instance_exec` blocks on their bound
  receiver. Keep method removals visible when the receiver is unknown.
- Resolve `super` through namespace aliases and Ruby's core ancestors.
  Use the implicit method's own arguments for comparisons, string conversion
  and reflection hooks.
- Track string-named module functions, `attr` declarations and qualified
  `Struct` and `Data` assignments. Skip phantom readers for `attr_writer`
  and treat the name and options of a `Struct` separately from its members.
- Handle custom accessor macros and singleton-class declarations. Track
  calls to overridden `Data.define` and `Struct.new` factories.
- Reduce repeated work when indexing definitions, registering entry points,
  hashing grouped declarations and copying module function calls.
- Follow RuboCop callbacks, lifecycle hooks and predicates called from
  `def_node_matcher` and `def_node_search` patterns.
- Resolve fixed paths relative to `__dir__` in `require`, `require_relative`
  and `autoload`. Separate file loading from the execution of method bodies.
- Track possible calls through dynamically named methods and bound method
  objects. Limit name-based lookups when a literal prefix guard applies.
- Reduce repeated work in graph resolution, canonicalization and definition
  lookup. Record the running engine version in live benchmark results.
- Preview a removal with a unified diff that supports `git apply --check`.
  Recheck constant aliases across files and reject stale definitions,
  shared lines and invalid Ruby before running the verification command.
- Show observed executions without a known path in `why` and handle live
  definitions in human-readable `explain` output.
- Track names captured by `define_method` and `define_singleton_method` in
  small literal array loops. Handle forwarded blocks, implicit block
  parameters and interpolated aliases without aborting the scan.
- Follow bounded `const_get` lookups and virtual calls on inherited and
  mixed-in methods. Account for mutable aliases, nested scopes, reflective
  constant writes and receiver visibility in dynamic sends.
- Check nested dispatch, possible initializers and file setup calls when
  propagating uncertainty from production code.
- Reuse source reads during scoring, index blockers by exact symbol and
  release each benchmark sample's graph before analyzing the next one.
- Keep methods called from unresolved runtime targets out of the removal
  queue. `why-not` shows the originating call under `uncertain_caller`.
- Follow constructors through aliases of `new`, inherited factories, `super`,
  local variables and frozen literal registries. Keep dispatch conservative
  when a custom `new` can return an object of a different class.
- Protect definitions used by the four `method_defined?` predicates, including
  overrides that hide inherited methods of a different visibility.
- Resolve constants on demand, including qualified assignments and namespace
  aliases. Account for lexical shadowing, mixins and conditional writes.
  Apply named and inline visibility modifiers to the correct receiver.
- Reduce allocations during evidence validation while preserving payload
  limits and canonical bytes. Reuse indexes for derived call sites, dispatch
  constraints and module host lookups.
- Resolve `instance_method` and `public_instance_method` against instance
  methods, including inherited methods and callbacks invoked through
  `bind_call` or `bind(...).call`. Keep eligible methods on known receivers
  out of removal candidates when the name is dynamic.
- Report a null exit status when `verify` times out and keep truncated
  command output valid UTF-8 in JSON.
- Count graph edges directly when building report summaries.
- Recognize calls in adjacent and multiline ERB tags, including Ruby executed
  inside HTML comments. Keep escaped tags and ERB comments out of the results.
- Keep private methods out of removal candidates when caller discovery is
  incomplete or a template or configuration file references them. Search
  runtime files before test fixtures and handle empty reference files.
- Add `analyze --profile` to show phase timings and include performance
  diagnostics in JSON, YAML and NDJSON. Correct the dispatch cache counters
  and exclude memory sampling overhead from phase timings.
- Track callbacks passed through `public_method` and follow method names stored
  in local variables when Ruby code selects from a known set of names.
- Keep ambiguous public `respond_to?` targets out of removal candidates and
  respect the visibility flag when resolving non-public methods.
- Reduce allocations when computing definition IDs and serializing evidence.
  Index call sites once per `--self-check` run. Identifiers stay the same.
- Continue the internal analysis-boundary refactor after the 0.4.0 release;
  behavior and report contracts remain compatible.

## 0.4.0 - 2026-08-18

- Separate priority confidence from reachability state, analysis completeness, and actionability. Blocked findings are never actionable.
- Change the default CI gate to `new_review_candidate`; legacy confidence thresholds remain accepted for compatibility and `doctor` reports their weaker safety contract.
- Add `doctor`, `feedback compare/export-fixtures/verify`, physical-definition causal report diffing, and isolated `plan`/`patch`/`verify` removal workflow commands.
- Extend finite literal and constant registries with conservative `Hash#fetch`/`dig`, array-index, and reflective callable lookup without using runtime non-observation as deadness evidence.

## 0.3.0 - 2026-08-13

- Preserve repeated and reopened Ruby definitions as distinct physical graph nodes while retaining logical method names for compatibility; ambiguous runtime references no longer silently select one definition.
- Record structured call-site resolution, scoped blockers, evidence grades, and analyzer provenance, with conservative adaptation for existing custom static analyzers.
- Store graph evidence once and expose exact, conservative, and scope-filtered observed views while preserving conservative reachability and the existing nested edge JSON.
- Separate runtime, test, and external roots; library mode now protects public and protected APIs from dead-code findings, with optional conservative roots for every production file.
- Separate analysis, repository reference, and report scopes so output filters cannot remove callers from the graph; reference-only Ruby definitions are not reported, and narrowed scans expose entry-point and symlink diagnostics.
- Block candidates that still appear in unparsed templates or configuration, with bounded file/line/snippet diagnostics and safe limits for common names, generated content, binary files, and oversized inputs.
- Add `why-not` human and versioned JSON diagnostics covering physical definitions, examined calls and resolutions, blockers, world policy, external text matches, analysis failures, enabled rules, and suggested evidence.
- Write physical-definition baseline schema v2 while continuing to read logical v1 baselines; CI now stops for an explicit review when a legacy entry maps to multiple definitions.
- Expose legacy and physical fingerprints additively in JSON and SARIF, and show both logical-symbol and physical-definition candidate views in benchmark output.
- Fail closed on analyzer, parser, source-revision, reference-scan, and unsafe RTA failures; expose explicit health status, strict-health policy, machine-readable failure reports, and graph self-checks.
- Harden Ruby semantic traversal and finite value flow for modifier definitions, default arguments, dynamic sends, short-circuit paths, unsupported control flow, reflective hooks, and receiver-aware core protocol calls.
- Add conservative Rails and framework conventions for generated methods, associations, enums, scopes, callbacks, ActionCable, ActiveJob, Sidekiq, GraphQL, serializers, ViewComponent, routes, ERB, inflections, and structural dependency detection.
- Add bounded and deterministic external-reference scanning with qualified-owner matching, streaming limits, byte/match/time budgets, unsafe-skip blockers, and safe repository discovery.
- Add deterministic NDJSON graph export, content-addressed cache metadata, reproducible runtime artifacts, performance distributions, macro-averaged evaluation, AST fuzzing, runtime target oracles, mutation safety harnesses, and a generated semantics matrix.

## 0.2.1 - 2026-08-04

- Prevent unsafe dead-code recommendations when runtime dispatch, source parsing, or an analyzer is incomplete; affected methods are now reported as low-confidence `blocked` findings with the reason and source location.
- Make the default analysis conservative: RTA no longer deletes broader static edges, runtime observations only prove liveness, and quarantine expiry requests review without increasing deadness confidence.
- Harden remote Coverband/Redis evidence loading with verified TLS, bounded DNS/connect/read/write/total deadlines, strict payload and RESP limits, safe deserialization, and credential-redacted errors.
- Add reproducible five-corpus release auditing with reviewed candidate transitions, safety-invariant and adversarial suites, provenance-bound artifacts, and fail-closed wall-time/RSS budgets.

## 0.2.0 - 2026-08-03

- **Breaking:** Reports now omit `low` confidence findings by default, substantially reducing noisy output. Pass `--min-confidence low` to retain the previous output.
- Improve analysis accuracy for qualified and inherited constants, implicit constructors, ambiguous calls, Ruby protocols, and framework callbacks, including Rails and RuboCop entry points.
- Speed up analysis of large projects by indexing and caching call-graph resolution and resolving each call site only once.
- Add `why` and `explain` commands to show shortest reachability paths, uncertainty, nearby live symbols, and confidence-score components in human or JSON output.
- Add `report.include` and `report.exclude` to limit reported paths without removing code from the call graph, and warn when scan-path filters hide potential entry points.
- Make CI and dynamic analysis more reliable with corrected ratchet behavior, hardened TracePoint/Coverage/Coverband imports, deterministic report ordering, and line-ending-safe quarantine writes.

## 0.1.0 - 2026-07-09

- Initial implementation.
