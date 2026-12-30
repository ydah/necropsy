<h1 align="center">
  <a href="https://ydah.github.io/necropsy/"><img src="site/public/favicon.svg" width="80" alt=""></a><br>
  necropsy
</h1>

<p align="center">
  <a href="https://rubygems.org/gems/necropsy"><img src="https://img.shields.io/gem/v/necropsy?style=flat-square&amp;label=gem&amp;color=319e8c&amp;logo=rubygems&amp;logoColor=white" alt="RubyGems version"></a>
  <a href="necropsy.gemspec"><img src="https://img.shields.io/badge/Ruby-3.2%2B-cc342d?style=flat-square&amp;logo=ruby&amp;logoColor=white" alt="Ruby &gt;= 3.2.0"></a>
  <a href="https://github.com/ydah/necropsy/actions/workflows/main.yml"><img src="https://img.shields.io/github/actions/workflow/status/ydah/necropsy/main.yml?style=flat-square&amp;branch=main&amp;label=CI" alt="CI status"></a>
</p>

<p align="center"><a href="https://ydah.github.io/necropsy/">Website</a></p>

<p align="center">
  <a href="#features">Features</a> · <a href="#installation">Installation</a> · <a href="#quick-start">Quick Start</a> · <a href="#configuration">Configuration</a> · <a href="#development">Development</a>
</p>



A safety-first dead-code detector for Ruby projects.

Necropsy builds a unified call graph from Ruby definitions, static call-site
evidence, framework entry points, and optional runtime observations. It reports
code that may be removable while keeping unresolved dispatch, incomplete scans,
and external references visible as blockers.

## Features

- Prism-based analysis of ordinary, singleton, delegated, aliased, forwarded,
  reopened, and dynamically defined methods
- Physical-definition identities so duplicate and reopened methods remain
  independently reviewable
- Static name resolution, CHA, rank-only RTA hints, and conservative Ruby value
  flow
- Constructor lookup through class aliases, frozen registries, bounded
  `const_get` lookups, inherited factories and overrides of `new` that
  delegate to `super`
- Reflective calls through `method`, `public_method`, `instance_method` and
  `public_instance_method`, including `bind_call` and `bind(...).call`
- Visibility-aware checks with `method_defined?`, `public_method_defined?`,
  `protected_method_defined?` and `private_method_defined?`
- Ruby inheritance and mixin callbacks, including private hooks and calls
  triggered by `Class.new`
- Rails routes, callbacks, views, components, migrations, plain Ruby, and test
  entry points
- RuboCop event handlers, lifecycle hooks and calls from NodePattern matchers
  and searches
- Optional positive runtime evidence from TracePoint, Ruby Coverage, and
  Coverband-compatible artifacts
- `unreachable`, `blocked`, and `test_only_reachable` classifications with
  confidence, actionability, and analysis-health metadata
- Human, JSON, YAML, NDJSON, SARIF, and GitHub Actions output
- Baselines, quarantine annotations, causal diffs, isolated removal plans, and
  CI guardrails

## Installation

Add Necropsy to the development or test group in your `Gemfile`:

```ruby
group :development, :test do
  gem "necropsy", require: false
end
```

Install the bundle and verify the CLI:

```bash
bundle install
bundle exec necropsy --version
```

### Requirements

- Ruby 3.2 or newer
- Prism 1.x (installed through the gem dependency)

## Quick Start

Generate a physical-definition baseline:

```bash
bundle exec necropsy baseline --root .
```

Run an interactive report:

```bash
bundle exec necropsy analyze --root . --format human
```

The default report shows medium-and-higher confidence findings. Include
exploratory findings explicitly when needed:

```bash
bundle exec necropsy analyze --root . --min-confidence low
```

To find the slowest analysis phases, run `bundle exec necropsy analyze --profile`.
The human report stays on stdout. Timings and the scan cache status go to
stderr. JSON, YAML and NDJSON reports include timings, allocations and
`scan_cache_status` under `diagnostics.performance`. The status is `hit` when
Necropsy reuses a scan, `miss` when it saves a fresh scan, `disabled` when
caching is off and `unavailable` when it cannot use or save the cache.
Compare `candidate_selection`, `reference_barrier`
and `scoring` to see where the time goes. Scoring runs once after reference
checks. The total excludes report rendering.

### Export the call graph

Use `--include-graph` for JSON or YAML. NDJSON always includes the graph
and lets you process one record at a time. The following commands validate
the graph before writing the report.

```bash
mkdir -p tmp
bundle exec necropsy analyze --self-check --format json --include-graph > tmp/report.json
bundle exec necropsy analyze --self-check --format yaml --include-graph > tmp/report.yml
bundle exec necropsy analyze --self-check --format ndjson > tmp/graph.ndjson
```

Each NDJSON line has a `record` type and a `data` object. The stream starts
with `report`, includes graph records such as `node`, `call_site`, `edge`
and `evidence`, and ends with `graph_metadata`. When present, the last
record lists all `evidence_collisions` and `resolution_conflicts`. Check the
exit status before using a saved report. You can pass the stream directly to
`diff`, `feedback`, `plan`, `patch` or `verify`. Keep the header and the
final record so Necropsy can detect an interrupted export.

### Check for new actionable candidates in CI

```bash
bundle exec necropsy check --root .
```

The check uses `.necropsy_baseline.yml` by default. A new candidate requires
review and causes a non-zero exit status. Incomplete analysis also fails
the check by default.

Use `check --format json` to collect a report in CI. A passing check writes
an empty `findings` array. Baseline review and ratchet messages go to
stderr. Check the exit status even when the array is empty. For example, a
baseline entry may require review when it has no matching definition.

`check --diff-base origin/main` limits new candidates to files changed
between the merge base and `HEAD`, relative to `--root`. The analysis still
covers the project, including callers in unchanged files.

## Investigate a Finding

Use `why` to see an evidenced reachability path:

```bash
bundle exec necropsy why 'MyService#call' --root .
```

If runtime evidence records an execution without a path from a known entry
point, `why` reports the observation and leaves the caller unknown.

Use `why-not` when a candidate needs a refutable explanation:

```bash
bundle exec necropsy why-not 'LegacyService#unused' --root . --format json
```

Use `explain` to inspect confidence components, blockers, assumptions, and the
recommended next evidence:

```bash
bundle exec necropsy explain 'LegacyService#unused' --root .
```

Logical symbols that resolve to multiple physical definitions are reported as
ambiguous. Pass the complete `definition_id` shown by the diagnostic output to
review one definition at a time.

A `method_presence` blocker means that removing a definition may change the
result of a Ruby method existence check. For example,
`Job.private_method_defined?(:run)` can change from false to true if removing
a public override reveals an inherited private method. The check alone does
not make calls inside `run` reachable. Passing `false` as the second argument
limits the check to methods defined directly on the receiver.

An `uncertain_caller` blocker means a method could run through a call whose
target Necropsy could not identify. For example, if a command dispatcher
calls `handler.call` and several handlers match, one of their `call` methods
may invoke a private helper. Necropsy keeps that helper out of the removal
queue and records the possible handler and call site in `why-not`. The
runtime path stays unknown.

The same safeguard applies to an initializer reached through an unknown
class and to setup code in a file with no known load path. For example, if
production calls `Job.run` but Necropsy cannot find the line that loads
`job.rb`, `why-not` can point to `Job.run` as the reason to review calls at
the top level of that file. If a project has no known production entry point,
Necropsy flags methods called from non-test file bodies for review. Those
calls stay out of production paths until an entry point is identified.

When a definition has a known name and an unknown receiver, Necropsy
checks that name across possible owners. For example, `def item.run`
can affect other definitions of `run`. Calls inside the method and its
default arguments may also keep helpers in the review queue. A computed
name or a separately supplied Proc can require a broader review.

## Safe Removal Workflow

Compare two saved graph reports, or compare a Git revision with the current
working tree. Use `--head REV` to compare two commits. For revision
comparisons, allow temporary disk space for the Git archive and extracted
files of one revision at a time.

```bash
bundle exec necropsy diff --base tmp/base.ndjson --head tmp/head.json
bundle exec necropsy diff --root . --base origin/main
```

Use `analyze` for both reports and keep the project root, configuration
and report path filters the same. Check `validation.comparable` before
interpreting an empty diff. If it is false, `validation.reasons` explains
why Necropsy skipped reachability changes. Regenerate older filtered
reports that lack scope information. A `check` report only covers the
findings selected by the check.

To inspect the proposed edit, replace `def:v1:...` with the complete
`definition_id` from the report. Neither command changes the source file.

```bash
bundle exec necropsy patch --root . --report tmp/head.json \
  --candidate 'def:v1:...' --output tmp/removal.patch
git apply --check tmp/removal.patch
```

`patch` and `verify` require an unblocked review or verified candidate.
Keep reports and generated patches under `tmp/` to keep them out of the
source snapshot. When a report includes a snapshot, the commands check it
against the current files before proposing an edit or running tests. Rerun
analysis if the inputs changed. For older reports without a snapshot, the
commands can check the definition and declarations but may miss new callers.
Pass the same `--config` file you used for `analyze`.

Both commands recheck the definition, its owner and declarations in other
files, then parse the proposed edit. For example, `alias run work`,
`private :work` and `module_function :work` require `work` to exist when Ruby
loads the file. A `declaration_dependency` diagnostic points to that use
even if no call reaches the method body.

The commands accept standalone
`def` statements, including inline visibility modifiers, and literal
`define_method` or `define_singleton_method` blocks. If multiple definitions
share the source lines, review the edit manually. Rerun analysis if the
reported definition has changed.

Create a removal plan and run the project's test command in a temporary
checkout with the proposed deletion applied.

```bash
bundle exec necropsy plan \
  --report tmp/head.json \
  --candidate 'def:v1:...' \
  --output tmp/removal-proof.json

bundle exec necropsy verify \
  --root . \
  --report tmp/head.json \
  --candidate 'def:v1:...' \
  -- bundle exec rspec
```

`confidence` ranks evidence; it does not prove that removal is safe. The
actionability and analysis-health fields distinguish review candidates from
blocked or incomplete results.

## Runtime Evidence

Runtime observations are positive-only: observed execution can keep a method
alive, but the absence of an observation is never treated as proof that a method
is dead.

Record TracePoint or Coverage evidence while running a script or command:

```bash
bundle exec necropsy record \
  --root . \
  --output tmp/necropsy_trace_point.yml \
  -- script/runner.rb

bundle exec necropsy coverage \
  --root . \
  --output tmp/necropsy_coverage.yml \
  -- bundle exec rspec
```

Compare static findings with observed targets or export positive runtime
fixtures:

```bash
bundle exec necropsy feedback compare \
  --report tmp/static.json \
  --observed tmp/runtime-targets.json

bundle exec necropsy feedback export-fixtures \
  --report tmp/static.json \
  --observed tmp/runtime-targets.json \
  --output spec/fixtures/runtime_feedback
```

## Configuration

Create `.necropsy.yml` in the project root. The default configuration analyzes
an application world and uses known load roots:

```yaml
analysis:
  world: application # application | library
  load_roots: known # known | all

paths:
  analyze: ["app/**/*.rb", "lib/**/*.rb"]
  reference: ["**/*"]
  exclude: ["app/legacy/**/*.rb"]

report:
  include: ["app/**", "lib/**"]
  exclude: ["lib/generated/**"]

ci:
  baseline: .necropsy_baseline.yml
  fail_on: new_review_candidate
```

Important scope rules:

- `paths.analyze` selects Ruby definitions eligible for findings.
- `paths.reference` discovers callers and references outside the analysis
  scope; it defaults to the whole repository.
- `report.include` and `report.exclude` filter output only. They do not remove
  graph nodes, callers, or entry points.
- `analysis.world: library` protects non-test public and protected methods as
  external roots for open-world libraries.
- `ci.fail_on: new_review_candidate` is the default safety gate. Legacy
  confidence thresholds remain available for compatibility.

The scan cache is enabled by default. Necropsy checks the paths and contents
of analyzed files and reference files, along with the scan configuration.
Touching a file preserves the cache. Editing it invalidates the cache even
when its size and modification time stay the same.

### Ruby hooks and mixins

When Necropsy resolves the parent in `class Job < Parent` or
`Class.new(Parent)`, it follows `Parent.inherited` and its helpers.
It also follows the hooks on each known module passed to a mixin operation.

| Operation | Hooks on `Feature` |
| --- | --- |
| `include Feature` | `append_features`, `included` |
| `prepend Feature` | `prepend_features`, `prepended` |
| `extend Feature` | `extend_object`, `extended` |

For `Job = Class.new(Parent) { ... }` and `Feature = Module.new { ... }`,
methods defined in the block belong to the new class or module. Constant
lookup in the block still uses the surrounding lexical scope.
With an explicit receiver, `Job.define_method(:run) { prepare }` defines
`Job#run`. Necropsy records `Job#run` as the caller of `prepare`.

Defining a method can call `method_added`. Removing or undefining one can
call `method_removed` or `method_undefined`. Necropsy follows these hooks
and their `singleton_method_*` counterparts in declaration order within
a file. When load order is unknown, several hooks may be possible.

These calls keep their original caller. A hook reached only through a
test can appear as `test_only_reachable`. If a test prepends a fake
implementation, Necropsy follows it even when the call goes through
production code. The test graph keeps both paths because tests can run
before and after the prepend. Production lookup still uses the original
method table.

An override such as `def self.include(*) = super(Feature)` installs
`Feature` when called. Conditional mixins can change the lookup order at
runtime. Check the reported blockers before removing methods on those paths.

### Implicit Ruby calls

With the default analyzers, Necropsy follows calls made by Ruby on a
known receiver. A comparison such as `price < limit` can reach
`Price#<=>` through `Comparable`. In `case value`, a `when matcher`
condition calls `matcher === value`. If a class makes a method private
or undefines it, an explicit call can reach its `method_missing` hook.

Necropsy also follows `each` in a `for` loop and conversion methods such
as `to_a` in `[*items]`, `to_hash` in `{ **options }` and `to_ary` in
`first, second = pair`. Passing a known object as `&callback` can reach
its `to_proc` method even if the receiving method never yields.

`Array(items)` tries `to_ary` first. If that method is missing or returns
`nil`, Ruby can call `to_a`. `Hash(options)` can call `to_hash`. Necropsy
checks these conversions for known inputs, including simple factory
results. `String(item)` can reach `to_str` and then `to_s`, while string
interpolation such as `"#{item}"` can call `to_s` directly.

For example, the call to `Report.rows` reaches `Formatter#to_proc` through
a forwarded keyword argument.

```ruby
class Formatter
  def self.build = new
  def to_proc = ->(number) { number.to_s }
end

class Report
  def self.render(formatter:) = [1, 2].map(&formatter)
  def self.rows(...) = render(...)
end

Report.rows(formatter: Formatter.build)
```

Necropsy tracks positional and keyword arguments through `...`, `*args`
and `**options`. Omitting an argument can activate a default that passing
`nil` would skip. It also follows simple lambda calls and arguments
expanded from arrays and hashes returned by a method. When a wrapper
returns an argument, Necropsy can follow the caller's values through
lookups such as `wrap(options)[:formatter]` and `wrap(items).first`.

The same call can pass the formatter through a local hash.

```ruby
options = {}
options[:formatter] = Formatter.build
Report.rows(**options)
```

Necropsy tracks writes to small arrays and hashes, including writes
through local aliases. When the contents can change before the call,
the converter can appear as `blocked`. Check which values reach the
call before removing it.

For a class that includes `Enumerable`, the point where iteration starts
matters. In this example `first` can reach `Jobs#each`.

```ruby
class Jobs
  include Enumerable

  def each
    yield :pending
  end
end

pending = Jobs.new.select
pending.first
```

For `chain` and `zip`, Necropsy also checks the arguments. For example,
`[:ready].chain(Jobs.new).first` stops at `:ready`. Reading two items
with `first(2)` reaches `Jobs#each`. A filter between the chain and the
reader may need more inputs to produce the same number of results.
Necropsy also tracks nested readers and calls such as
`jobs.enum_for(:each_batch, 10).first`, where `10` goes to `each_batch`.

Creating and discarding the enumerator does not start iteration. If a
method returns the enumerator or passes it to another method, Necropsy
may report `each` and its helpers as `blocked`. Check where the caller
reads the result before removing them.

### RuboCop extensions

Necropsy detects RuboCop in dependency files. If those files are outside
the reference scope, add `frameworks: [rubocop]` to `.necropsy.yml`.
For subclasses of `RuboCop::Cop::Base` or `RuboCop::Cop::Cop`, it treats
instance methods starting with `on_` or `after_` and known hooks such as
`validate_config` as entry points. This includes callbacks from production
mixins. Ordinary helpers still need a caller.

For example, Necropsy follows `on_send` through the generated `candidate?`
method to the private predicate in this cop.

```ruby
class Check < RuboCop::Cop::Base
  def_node_matcher :candidate?, '(send #allowed_receiver? :run)'

  def on_send(node)
    add_offense(node) if candidate?(node)
  end

  private

  def allowed_receiver?(node)
    node&.const_type?
  end
end
```

Necropsy reads literal `def_node_matcher` and `def_node_search` patterns
without executing the extension. It follows implicit predicates and
qualified calls to known project constants. Dynamic patterns can leave
possible helpers marked for review.

### File loading

For `require`, `require_relative` and `autoload`, Necropsy can resolve a
path such as `"#{__dir__}/mixin/foo"` from the declaring file. A scanned
override of `__dir__`, additional interpolation or a path outside the
project keeps the lookup dynamic. Loading a file runs its top-level code.
Methods defined in that file have their own reachability paths.

## How It Works

1. **Discover** Ruby definitions and repository references with Prism and safe
   source discovery.
2. **Build** a physical-definition call graph from static analyzers, framework
   conventions, configured entry points, and positive runtime evidence.
3. **Resolve** calls conservatively. Partial or unknown dispatch produces a
   scoped blocker instead of speculative deadness.
4. **Classify** reachability, confidence, actionability, and analysis health.
5. **Report** findings in a human or machine-readable format, or compare them
   with a physical-definition baseline for CI.

Machine-readable reports use schema v2. The published contract is
[`schema/necropsy-report-v2.schema.json`](schema/necropsy-report-v2.schema.json).
The [documentation hub](docs/README.md) indexes migration guides, architecture
decisions, and frozen review records. The [0.4.0 migration guide](docs/migrations/0.4.0.md)
describes the actionability-aware CI and removal workflow changes.

## Repository Landing Page

The repository includes an Astro-based landing page in `site/` that explains
Necropsy's safety-first approach to Ruby dead-code analysis.

Run it locally:

```bash
cd site
npm ci
npm run dev
```

Build the static site for production:

```bash
npm run build
```

The workflow at `.github/workflows/deploy-pages.yml` deploys the site to
GitHub Pages after pushes to `main`. On the first deployment, set the
repository's Pages source to **GitHub Actions** in **Settings → Pages**.

## Development

Set up a checkout and run the complete local quality suite:

```bash
bin/setup
bundle exec rake
```

Run individual checks or build the gem:

```bash
bundle exec rspec
bundle exec rubocop
gem build necropsy.gemspec
```

Use `bin/console` for an interactive Ruby session with Necropsy loaded.

## Contributing

Bug reports and pull requests are welcome on
[GitHub](https://github.com/ydah/necropsy).

## License

Released under the [MIT License](https://opensource.org/licenses/MIT).
